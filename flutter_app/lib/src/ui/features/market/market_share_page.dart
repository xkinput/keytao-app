import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/keyboard_variants.dart' show activeVariantOf;
import '../../../rust/api/core.dart' as core;
import '../../../rust/api/market.dart' as market;
import '../../../rust/api/market.dart'
    show
        MarketErrorCodeDto,
        MarketErrorDto,
        MarketKindDto,
        MarketSchemeSharePreviewDto,
        MarketShareCandidateDto,
        MarketSharePreviewDto;
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../shell_frame.dart' show openSubPage;
import '../account/login.dart';
import '../input/add_scheme.dart' show showAddScheme;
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
  final _source = TextEditingController();

  late MarketKindDto _kind = widget.kind ?? MarketKindDto.theme;
  String? _pickedId;
  bool get _locked => widget.kind != null && widget.localId != null;

  List<ThemeSummaryDto> _ownThemes = const [];
  List<MarketShareCandidateDto> _ownSchemes = const [];
  List<KeyboardSummaryDto> _ownKeyboards = const [];
  List<InstalledPackageDto> _lastInstalledPackages = const [];
  bool _loadingOwn = true;

  MarketSharePreviewDto? _preview;
  MarketSchemeSharePreviewDto? _schemePreview;
  bool _loadingPreview = false;
  String? _previewError;
  int _previewRequestId = 0;

  bool _submitting = false;
  bool _submitted = false;
  bool _cancelRequested = false;
  bool _confirmingStop = false;
  bool _openingAccountDialog = false;
  bool _schemeUpdatedNotice = false;
  bool _limitReached = false;
  bool _authEnded = false;
  String? _bannerError;
  String? _fieldError;
  String? _sourceError;
  bool _nameEditedByUser = false;
  bool _sourceEditedByUser = false;

  AppController get _controller => widget.controller;

  bool get _isTooLarge {
    if (_kind == MarketKindDto.scheme) {
      final p = _schemePreview;
      return p != null && p.archiveBytes > p.maxArchiveBytes;
    }
    final p = _preview;
    return p != null && p.contentBytes > p.maxBytes;
  }

  @override
  void initState() {
    super.initState();
    _pickedId = widget.localId;
    _lastInstalledPackages = _controller.installedPackages;
    _controller.addListener(_controllerChanged);
    if (_locked) {
      _loadingOwn = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_loadPreview(fillName: true, fillSource: true));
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
    _source.dispose();
    super.dispose();
  }

  void _controllerChanged() {
    if (!mounted) return;
    if (_submitting && _kind == MarketKindDto.scheme) {
      setState(() {});
    }
    if (_authEnded && _controller.accountUser != null) {
      setState(() {
        _authEnded = false;
        _bannerError = null;
      });
    }
    if (!identical(_controller.installedPackages, _lastInstalledPackages)) {
      _lastInstalledPackages = _controller.installedPackages;
      if (!_submitting && !_submitted) {
        if (_locked) {
          if (_kind == MarketKindDto.scheme &&
              _pickedId != null &&
              !_loadingPreview) {
            unawaited(_loadPreview(fillName: false, fillSource: false));
          }
        } else if (!_loadingOwn) {
          unawaited(_loadOwnItems());
        }
      }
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
    List<MarketShareCandidateDto> ownSchemes = _ownSchemes;
    try {
      final allThemes = await core.getThemeLibrary();
      ownThemes = [
        for (final theme in allThemes)
          if (!theme.builtIn) theme,
      ];
    } catch (_) {
      ownThemes = const [];
    }
    try {
      ownSchemes = await market.marketShareSchemeCandidates();
    } catch (_) {
      ownSchemes = const [];
    }
    if (!mounted) return;
    final ownKeyboards = [
      for (final keyboard in _controller.keyboards)
        if (!keyboard.builtIn) keyboard,
    ];
    setState(() {
      _ownThemes = ownThemes;
      _ownSchemes = ownSchemes;
      _ownKeyboards = ownKeyboards;
      _loadingOwn = false;
    });

    final currentIds = switch (_kind) {
      MarketKindDto.theme => [for (final t in ownThemes) t.id],
      MarketKindDto.scheme => [for (final s in ownSchemes) s.schemeKey],
      MarketKindDto.keyboard => [for (final k in ownKeyboards) k.id],
    };

    final validPicked = _pickedId != null && currentIds.contains(_pickedId);
    if (!validPicked) {
      _selectFirstForCurrentKind(
        fillName: initial || !_nameEditedByUser,
        fillSource: initial || !_sourceEditedByUser,
      );
    } else if (_kind == MarketKindDto.scheme && !_loadingPreview) {
      unawaited(
        _loadPreview(
          fillName: initial && _name.text.isEmpty,
          fillSource: initial && _source.text.isEmpty,
        ),
      );
    } else if (_kind != MarketKindDto.scheme &&
        _preview == null &&
        !_loadingPreview) {
      unawaited(
        _loadPreview(
          fillName: initial && _name.text.isEmpty,
          fillSource: initial && _source.text.isEmpty,
        ),
      );
    }
  }

  void _selectFirstForCurrentKind({
    required bool fillName,
    bool fillSource = true,
  }) {
    final ({String id, String name, String? defaultSource})? first = switch (
        _kind) {
      MarketKindDto.theme =>
        _ownThemes.isEmpty
            ? null
            : (
                id: _ownThemes.first.id,
                name: _ownThemes.first.name,
                defaultSource: null,
              ),
      MarketKindDto.scheme =>
        _ownSchemes.isEmpty
            ? null
            : (
                id: _ownSchemes.first.schemeKey,
                name: _ownSchemes.first.displayName,
                defaultSource: _ownSchemes.first.defaultSource,
              ),
      MarketKindDto.keyboard =>
        _ownKeyboards.isEmpty
            ? null
            : (
                id: _ownKeyboards.first.id,
                name: _ownKeyboards.first.name,
                defaultSource: null,
              ),
    };
    setState(() {
      _pickedId = first?.id;
      _preview = null;
      _schemePreview = null;
      _previewError = null;
      _fieldError = null;
      _sourceError = null;
      _schemeUpdatedNotice = false;
      if (fillName) {
        _name.text = first?.name ?? '';
        _nameEditedByUser = false;
      }
      if (_kind == MarketKindDto.scheme && fillSource) {
        _source.text = first?.defaultSource ?? '';
        _sourceEditedByUser = false;
      }
    });
    if (first != null) {
      unawaited(_loadPreview(fillName: fillName, fillSource: fillSource));
    } else {
      _previewRequestId++;
      if (mounted) setState(() => _loadingPreview = false);
    }
  }

  void _onKindChanged(MarketKindDto next) {
    if (next == _kind || _submitting) return;
    setState(() {
      _kind = next;
      _limitReached = false;
      _bannerError = null;
      _fieldError = null;
      _sourceError = null;
      _schemeUpdatedNotice = false;
    });
    _selectFirstForCurrentKind(fillName: true, fillSource: true);
  }

  void _onPick(String id, String name, {String? defaultSource}) {
    if (id == _pickedId || _submitting) return;
    setState(() {
      _pickedId = id;
      _limitReached = false;
      _bannerError = null;
      _preview = null;
      _schemePreview = null;
      _previewError = null;
      _fieldError = null;
      _sourceError = null;
      _schemeUpdatedNotice = false;
      _name.text = name;
      _nameEditedByUser = false;
      if (_kind == MarketKindDto.scheme) {
        _source.text = defaultSource ?? '';
        _sourceEditedByUser = false;
      }
    });
    unawaited(_loadPreview(fillName: true, fillSource: true));
  }

  Future<void> _loadPreview({
    required bool fillName,
    bool fillSource = false,
    bool keepUpdateNotice = false,
  }) async {
    final localId = _pickedId;
    if (localId == null) return;
    final requestId = ++_previewRequestId;
    final previousSha = _kind == MarketKindDto.scheme
        ? _schemePreview?.sha256
        : null;
    setState(() {
      _loadingPreview = true;
      _previewError = null;
    });
    try {
      if (_kind == MarketKindDto.scheme) {
        final preview = await market.marketShareSchemePreview(
          schemeKey: localId,
        );
        if (!mounted || requestId != _previewRequestId) return;
        final changed = previousSha != null && previousSha != preview.sha256;
        setState(() {
          _schemePreview = preview;
          _preview = null;
          _loadingPreview = false;
          if (keepUpdateNotice || changed) {
            _schemeUpdatedNotice = true;
          }
          if (fillName &&
              !_nameEditedByUser &&
              preview.defaultName.isNotEmpty) {
            _name.text = preview.defaultName;
          }
          if (fillSource && !_sourceEditedByUser) {
            _source.text = preview.defaultSource ?? '';
          }
        });
      } else {
        final preview = await market.marketSharePreview(
          kind: _kind,
          localId: localId,
        );
        if (!mounted || requestId != _previewRequestId) return;
        setState(() {
          _preview = preview;
          _schemePreview = null;
          _loadingPreview = false;
          if (fillName &&
              !_nameEditedByUser &&
              preview.defaultName.isNotEmpty) {
            _name.text = preview.defaultName;
          }
        });
      }
    } catch (failure) {
      if (!mounted || requestId != _previewRequestId) return;
      final classified = classifyMarketError(failure);
      setState(() {
        _preview = null;
        _schemePreview = null;
        _loadingPreview = false;
        _previewError = classified.message;
      });
    }
  }

  bool _validateFields() {
    final name = _name.text.trim();
    final desc = _description.text.trim();
    if (name.isEmpty || marketCharCount(name) > marketNameMaxChars) {
      setState(() {
        _fieldError = '请填写 1 到 64 个字符的名称';
        _sourceError = null;
      });
      return false;
    }
    if (marketCharCount(desc) > marketDescriptionMaxChars) {
      setState(() {
        _fieldError = '介绍不能超过 200 个字符';
        _sourceError = null;
      });
      return false;
    }
    if (_kind == MarketKindDto.scheme) {
      final source = _source.text.trim();
      if (source.isEmpty || marketCharCount(source) > marketSourceMaxChars) {
        setState(() {
          _fieldError = null;
          _sourceError = '请填写 1 到 300 个字符的来源';
        });
        return false;
      }
    }
    return true;
  }

  void _openAccountDialogForShare() {
    if (_openingAccountDialog) return;
    _openingAccountDialog = true;
    unawaited(
      showAccountDialog(
        context,
        _controller,
        onSignedIn: () {
          if (mounted) unawaited(_submit());
        },
      ).whenComplete(() {
        _openingAccountDialog = false;
      }),
    );
  }

  void _handleShareTap() {
    if (_submitting || _submitted || _limitReached || _isTooLarge) return;
    if (!_validateFields()) return;
    if (_pickedId == null) return;
    if (_kind == MarketKindDto.scheme
        ? _schemePreview == null
        : _preview == null) {
      return;
    }

    if (_controller.accountUser == null) {
      _openAccountDialogForShare();
      return;
    }
    unawaited(_submit());
  }

  Future<void> _confirmStopUpload() async {
    if (!_submitting || _confirmingStop) return;
    _confirmingStop = true;
    try {
      final stop = await confirm(
        context,
        title: '正在分享，确定要停止吗？',
        cancel: '继续分享',
        ok: '停止',
        danger: true,
      );
      if (!stop || !mounted || !_submitting) return;
      _cancelRequested = true;
      try {
        await market.marketCancelShare();
      } catch (_) {}
      if (!mounted) return;
      setState(() => _submitting = false);
      final navigator = Navigator.of(context);
      if (navigator.canPop()) {
        navigator.pop();
      }
    } finally {
      _confirmingStop = false;
    }
  }

  bool _isSchemePackageChangedError(Object failure) =>
      _kind == MarketKindDto.scheme &&
      failure is MarketErrorDto &&
      failure.code == MarketErrorCodeDto.invalid &&
      failure.message.contains('已更改');

  Future<void> _submit() async {
    if (_submitting || _submitted || _isTooLarge) return;
    final localId = _pickedId;
    if (localId == null) return;
    if (_kind == MarketKindDto.scheme
        ? _schemePreview == null
        : _preview == null) {
      return;
    }
    if (!_validateFields()) return;
    final name = _name.text.trim();
    final desc = _description.text.trim();
    final source = _source.text.trim();
    _cancelRequested = false;
    setState(() {
      _submitting = true;
      _bannerError = null;
      _fieldError = null;
      _sourceError = null;
      _schemeUpdatedNotice = false;
      _authEnded = false;
    });
    try {
      if (_kind == MarketKindDto.scheme) {
        await market.marketShareScheme(
          schemeKey: localId,
          name: name,
          description: desc,
          source: source,
          expectedSha256: _schemePreview!.sha256,
        );
      } else {
        await market.marketShare(
          kind: _kind,
          localId: localId,
          name: name,
          description: desc,
        );
      }
      _submitted = true;
      notifyMarketCatalogChanged(_controller);
      if (_cancelRequested || !mounted) return;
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
      if (_cancelRequested || !mounted) return;
      if (_isSchemePackageChangedError(failure)) {
        setState(() {
          _submitting = false;
          _bannerError = null;
          _fieldError = null;
          _sourceError = null;
          _schemeUpdatedNotice = true;
        });
        unawaited(
          _loadPreview(
            fillName: false,
            fillSource: false,
            keepUpdateNotice: true,
          ),
        );
        return;
      }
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
    switch (_kind) {
      case MarketKindDto.theme:
        await showThemeEditorDialog(context, controller: _controller);
      case MarketKindDto.scheme:
        showAddScheme(context, _controller);
        return;
      case MarketKindDto.keyboard:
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
    final isScheme = _kind == MarketKindDto.scheme;
    final schemeEmpty =
        isScheme && !_locked && !_loadingOwn && _ownSchemes.isEmpty;
    final picker = _locked ? null : _buildPicker(context);
    final stages = isScheme ? null : _buildPreviewStages(context);
    final form = schemeEmpty ? null : _buildForm(context);

    final canCancelSubmit = isScheme || _preview?.hasOwnPictures == true;

    return PopScope(
      // Plain themes and keyboards are one short request that cannot be stopped.
      canPop: !_submitting || !canCancelSubmit,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_confirmStopUpload());
      },
      child: PageScaffold(
        key: const ValueKey('market-share-page'),
        title: isScheme ? '分享方案' : '分享到在线市场',
        form: isScheme,
        onBack: () => Navigator.maybePop(context),
        gap: AppSpace.s16,
        children: [
          if (isScheme) ...[
            ?picker,
            ?form,
          ] else if (wide)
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
                    children: [?picker, ?form],
                  ),
                ),
              ],
            )
          else ...[
            ?picker,
            ?stages,
            ?form,
          ],
        ],
      ),
    );
  }

  Widget _buildPicker(BuildContext context) {
    final palette = AppPalette.of(context);
    final columns = WidthClass.of(context) == WidthClass.compact ? 2 : 3;
    final empty = switch (_kind) {
      MarketKindDto.theme => _ownThemes.isEmpty,
      MarketKindDto.scheme => _ownSchemes.isEmpty,
      MarketKindDto.keyboard => _ownKeyboards.isEmpty,
    };

    Widget content;
    if (_loadingOwn) {
      content = const AppCard(
        children: [Skeleton(lines: 3, label: '正在加载可分享项目…')],
      );
    } else if (empty) {
      final (icon, title, btnLabel, btnIcon, primary) = switch (_kind) {
        MarketKindDto.theme => (
          AppIcons.palette,
          '还没有可分享的个人主题',
          '编辑主题',
          AppIcons.pencil,
          false,
        ),
        MarketKindDto.scheme => (
          AppIcons.keyboard,
          '还没有可分享的方案',
          '添加方案',
          AppIcons.plus,
          true,
        ),
        MarketKindDto.keyboard => (
          AppIcons.keyboard,
          '还没有可分享的自定义键盘',
          '编辑键盘',
          AppIcons.pencil,
          false,
        ),
      };
      content = AppCard(
        children: [
          EmptyState(
            icon: icon,
            title: title,
            actions: [
              AppButton(
                btnLabel,
                key: const ValueKey('market-share-create-own'),
                icon: btnIcon,
                rank: primary ? ButtonRank.primary : ButtonRank.secondary,
                onPress: _submitting ? null : _openCreateOwn,
              ),
            ],
          ),
        ],
      );
    } else if (_kind == MarketKindDto.scheme) {
      content = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s8,
        children: [
          Semantics(
            header: true,
            child: Text(
              '选择方案',
              style: AppType.strong.copyWith(color: palette.muted),
            ),
          ),
          Semantics(
            container: true,
            label: '选择要分享的方案',
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s8,
              children: [
                for (final candidate in _ownSchemes)
                  _SchemePickOption(
                    key: ValueKey('market-pick-scheme-${candidate.schemeKey}'),
                    controller: _controller,
                    candidate: candidate,
                    selected: candidate.schemeKey == _pickedId,
                    onPress: _submitting
                        ? null
                        : () => _onPick(
                            candidate.schemeKey,
                            candidate.displayName,
                            defaultSource: candidate.defaultSource,
                          ),
                  ),
              ],
            ),
          ),
        ],
      );
    } else {
      final isTheme = _kind == MarketKindDto.theme;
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
            MarketKindDto.scheme: '方案',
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
          if (preview?.hasOwnPictures == true)
            Text(
              '图片会公开，请确认你有权分享。',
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

  Widget _buildSchemeUploadSummary(BuildContext context) {
    final palette = AppPalette.of(context);
    if (_previewError case final error? when !_loadingPreview) {
      return NoticeBanner(
        key: const ValueKey('market-share-preview-error'),
        tone: Tone.error,
        title: error,
        actions: [
          AppButton(
            '重试',
            icon: AppIcons.refresh,
            onPress: () => _loadPreview(
              fillName: !_nameEditedByUser,
              fillSource: !_sourceEditedByUser,
            ),
          ),
        ],
      );
    }
    if (_loadingPreview || _schemePreview == null) {
      return const AppCard(
        children: [Skeleton(lines: 3, label: '正在准备方案包…')],
      );
    }
    final preview = _schemePreview!;
    final info = preview.info;
    final over = preview.archiveBytes > preview.maxArchiveBytes;
    final sizeText =
        '${formatMarketBytes(preview.archiveBytes, limit: preview.maxArchiveBytes)}'
        '（上限 ${formatMarketBytes(preview.maxArchiveBytes)}）';
    final summary = formatSchemeUploadSummary(info);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s8,
      children: [
        Semantics(
          header: true,
          child: Text(
            '将要上传',
            style: AppType.strong.copyWith(color: palette.muted),
          ),
        ),
        Container(
          key: const ValueKey('market-share-upload-box'),
          padding: const EdgeInsets.symmetric(horizontal: AppSpace.s16),
          decoration: AppDecoration(
            color: palette.surfaceFill,
            border: palette.line,
            highlight: palette.highlight,
            radius: AppRadius.lg,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (summary.isNotEmpty) ...[
                _ShareSummaryRow(
                  label: '方案信息',
                  child: Text(
                    summary,
                    style: AppType.body
                        .merge(AppType.tabular)
                        .copyWith(color: palette.ink),
                  ),
                ),
                Container(height: 1, color: palette.line),
              ],
              _ShareSummaryRow(
                label: '大小',
                child: Text(
                  sizeText,
                  key: const ValueKey('market-share-size'),
                  style: (over ? AppType.strong : AppType.body)
                      .merge(AppType.tabular)
                      .copyWith(color: over ? palette.error : palette.ink),
                ),
              ),
              if (info.fileCount > 0)
                ..._fileRow(
                  key: const ValueKey('market-share-files'),
                  label: '文件',
                  count: info.fileCount,
                  onPress: () =>
                      unawaited(showMarketSchemeFilesDialog(context, info)),
                ),
              if (preview.excludedCount > 0)
                ..._fileRow(
                  key: const ValueKey('market-share-excluded'),
                  label: '不上传',
                  count: preview.excludedCount,
                  onPress: () => unawaited(
                    showMarketExcludedFilesDialog(context, preview),
                  ),
                ),
            ],
          ),
        ),
        if (_schemeUpdatedNotice)
          Text(
            '方案已更新，请再次确认',
            key: const ValueKey('market-share-scheme-updated'),
            style: AppType.caption.copyWith(color: palette.warningText),
          ),
      ],
    );
  }

  List<Widget> _fileRow({
    required Key key,
    required String label,
    required int count,
    required VoidCallback onPress,
  }) {
    final palette = AppPalette.of(context);
    return [
      Container(height: 1, color: palette.line),
      _ShareSummaryRow(
        key: key,
        label: label,
        onPress: onPress,
        child: Row(
          spacing: AppSpace.s8,
          children: [
            Expanded(
              child: Text(
                '$count 个',
                style: AppType.body
                    .merge(AppType.tabular)
                    .copyWith(color: palette.ink),
              ),
            ),
            Icon(
              AppIcons.chevronRight,
              size: AppIconSize.small,
              color: palette.mutedControl,
            ),
          ],
        ),
      ),
    ];
  }

  Widget? _buildUploadProgress(BuildContext context) {
    if (!_submitting || _kind != MarketKindDto.scheme) return null;
    return ListenableBuilder(
      listenable: _controller.progressListenable,
      builder: (context, _) {
        final transfer = _controller.cloudTransferProgress;
        final matching =
            transfer != null &&
            transfer.direction == 'upload' &&
            transfer.schemeKey == _pickedId;
        final total = matching
            ? transfer.totalBytes
            : _schemePreview?.archiveBytes ?? BigInt.zero;
        final sent = matching ? transfer.bytesTransferred : BigInt.zero;
        final fraction = matching && total > BigInt.zero
            ? (sent.toDouble() / total.toDouble()).clamp(0.0, 1.0)
            : null;
        final label = fraction == null
            ? '正在上传…'
            : '正在上传（${formatMarketBytes(sent)} / ${formatMarketBytes(total)}）';
        return AppProgress(
          key: const ValueKey('market-share-upload-progress'),
          label: label,
          value: fraction,
        );
      },
    );
  }

  Widget _buildForm(BuildContext context) {
    final palette = AppPalette.of(context);
    final touch = AppDensity.of(context).isTouch;
    final isScheme = _kind == MarketKindDto.scheme;
    final readyPreview = isScheme ? _schemePreview != null : _preview != null;
    final canSubmit =
        _pickedId != null &&
        readyPreview &&
        !_loadingPreview &&
        !_limitReached &&
        !_submitted &&
        !_isTooLarge;

    final themeOrKeyboardSize = !isScheme && _preview != null
        ? () {
            final p = _preview!;
            final over = p.contentBytes > p.maxBytes;
            final text =
                '${formatMarketBytes(p.contentBytes, limit: p.maxBytes)}'
                '（上限 ${formatMarketBytes(p.maxBytes)}）';
            return Row(
              spacing: AppSpace.s8,
              children: [
                Text('大小', style: AppType.caption.copyWith(color: palette.muted)),
                Expanded(
                  child: Text(
                    text,
                    key: const ValueKey('market-share-size'),
                    textAlign: TextAlign.end,
                    style: (over ? AppType.strong : AppType.caption)
                        .merge(AppType.tabular)
                        .copyWith(color: over ? palette.error : palette.muted),
                  ),
                ),
              ],
            );
          }()
        : null;

    final uploadProgress = _buildUploadProgress(context);

    final fields = Column(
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
                  onPress: _submitting ? null : _openAccountDialogForShare,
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
        if (isScheme)
          MarketCountedField(
            fieldKey: const ValueKey('market-share-source'),
            label: '来源',
            maxChars: marketSourceMaxChars,
            controller: _source,
            placeholder: '原作者或项目网址',
            enabled: !_submitting,
            error: _sourceError,
            onChanged: (_) {
              _sourceEditedByUser = true;
              if (_sourceError != null) setState(() => _sourceError = null);
            },
          ),
        ?themeOrKeyboardSize,
        if (!isScheme)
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
    );

    if (!isScheme) {
      return AppCard(children: [fields]);
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s16,
      children: [
        AppCard(children: [fields]),
        if (_pickedId != null) _buildSchemeUploadSummary(context),
        ?uploadProgress,
        Text(
          marketSchemeCopyrightShare,
          key: const ValueKey('market-share-copyright'),
          style: AppType.caption.copyWith(color: palette.muted),
        ),
        AppButton(
          '分享',
          key: const ValueKey('market-share-submit'),
          rank: ButtonRank.primary,
          icon: AppIcons.upload,
          block: true,
          busy: _submitting,
          onPress: canSubmit ? _handleShareTap : null,
        ),
      ],
    );
  }
}

class _SchemePickOption extends StatelessWidget {
  const _SchemePickOption({
    super.key,
    required this.controller,
    required this.candidate,
    required this.selected,
    required this.onPress,
  });

  final AppController controller;
  final MarketShareCandidateDto candidate;
  final bool selected;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final subtitle = schemeSourceKindLabel(candidate.packageSource);
    return Pressable(
      label: '${candidate.displayName}，$subtitle',
      radius: AppRadius.md,
      checked: selected,
      exclusive: true,
      onPress: onPress,
      builder: (context, state) {
        final hovered =
            state == PressState.hovered || state == PressState.pressed;
        return Container(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpace.s12,
            vertical: AppSpace.s12,
          ),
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
          child: Row(
            spacing: AppSpace.s12,
            children: [
              buildMarketSchemeTile(
                controller,
                candidate.displayName,
                size: 40,
              ),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: AppSpace.s2,
                  children: [
                    Text(
                      candidate.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppType.strong.copyWith(
                        color: selected ? palette.onAccentSoft : palette.ink,
                      ),
                    ),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppType.caption.copyWith(color: palette.muted),
                    ),
                  ],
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
        );
      },
    );
  }
}

class _ShareSummaryRow extends StatelessWidget {
  const _ShareSummaryRow({
    super.key,
    required this.label,
    required this.child,
    this.onPress,
  });

  final String label;
  final Widget child;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final row = LayoutBuilder(
      builder: (context, box) {
        final labelWidth = scaler.scale(64);
        final stacked = box.maxWidth < labelWidth + scaler.scale(110);
        if (stacked) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpace.s12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s4,
              children: [
                Text(label, style: AppType.caption.copyWith(color: palette.muted)),
                child,
              ],
            ),
          );
        }
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpace.s12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            spacing: AppSpace.s12,
            children: [
              SizedBox(
                width: labelWidth,
                child: Text(
                  label,
                  style: AppType.body.copyWith(color: palette.muted),
                ),
              ),
              Expanded(child: child),
            ],
          ),
        );
      },
    );
    if (onPress == null) return row;
    return Pressable(
      label: label,
      radius: AppRadius.sm,
      bounce: false,
      onPress: onPress,
      builder: (_, _) => row,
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
