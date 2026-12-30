import 'dart:async' show unawaited;

import 'package:material_ui/material_ui.dart';

import '../../../app/builtin_schemes.dart';
import '../../../app/controller.dart';
import '../../../app/keyboard_variants.dart';
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../input/scheme_view.dart';

/// Opens `<keyboard> · 推荐方案` for [keyboard], starting on [initialVariantId]
/// when [keyboard] has variants.
Future<void> showRecommendedSchemesDialog(
  BuildContext context,
  AppController controller,
  KeyboardSummaryDto keyboard, {
  String? initialVariantId,
}) => showAppDialog<void>(
  context,
  builder: (_) => _RecommendedSchemesDialog(
    controller: controller,
    keyboardId: keyboard.id,
    initialKeyboard: keyboard,
    initialVariantId: initialVariantId,
  ),
);

class _RecommendedSchemesDialog extends StatefulWidget {
  const _RecommendedSchemesDialog({
    required this.controller,
    required this.keyboardId,
    required this.initialKeyboard,
    this.initialVariantId,
  });

  final AppController controller;
  final String keyboardId;
  final KeyboardSummaryDto initialKeyboard;
  final String? initialVariantId;

  @override
  State<_RecommendedSchemesDialog> createState() =>
      _RecommendedSchemesDialogState();
}

class _RecommendedSchemesDialogState extends State<_RecommendedSchemesDialog> {
  String? _variantId;
  String? _switchingKey;
  String? _addingBundled;
  String? _error;

  AppController get _c => widget.controller;

  @override
  void initState() {
    super.initState();
    _variantId = widget.initialVariantId;
  }

  KeyboardSummaryDto get _keyboard =>
      _c.keyboards.where((k) => k.id == widget.keyboardId).firstOrNull ??
      widget.initialKeyboard;

  Future<void> _switch(
    RecommendedSchemeItem item,
    String targetKeyboardId,
    bool targetKeyboardCurrent,
  ) async {
    if (_switchingKey != null || _addingBundled != null || _c.busy) return;
    final rowKey = '${item.packageKey}:${item.schemaId}';
    setState(() {
      _switchingKey = rowKey;
      _error = null;
    });
    try {
      if (!targetKeyboardCurrent) {
        final applied = await _c.applyKeyboardProfile(targetKeyboardId);
        if (!applied) {
          throw StateError(_c.error ?? '切换键盘失败');
        }
      }
      if (item.packageKey.isNotEmpty) {
        final switched = await _c.selectPackageSchema(
          item.packageKey,
          item.schemaId,
        );
        if (!switched) {
          throw StateError(_c.packageError ?? _c.error ?? '切换方案失败');
        }
      }
    } catch (failure) {
      if (mounted) setState(() => _error = errorText(failure));
    } finally {
      if (mounted) setState(() => _switchingKey = null);
    }
  }

  Future<void> _install(
    RecommendedSchemeItem item,
    String targetKeyboardId,
    bool targetKeyboardCurrent,
  ) async {
    if (_switchingKey != null || _addingBundled != null || _c.busy) return;
    final pkg = item.packageKey;
    if (pkg.isEmpty) return;
    setState(() => _error = null);
    var ok = false;
    if (isBundledSchemePackage(pkg)) {
      final choice = bundledSchemeChoiceFor(pkg);
      if (choice == null) return;
      setState(() => _addingBundled = pkg);
      try {
        await _c.addBundledScheme(choice);
        ok = true;
      } catch (failure) {
        if (mounted) setState(() => _error = errorText(failure));
      } finally {
        if (mounted) setState(() => _addingBundled = null);
      }
    } else {
      try {
        if (pkg == 'wanxiang') {
          ok = await _c.manageWanxiang(true);
        } else if (pkg == 'easy_en') {
          ok = await _c.installAddon();
        } else if (_c.rimeAddons.containsKey(pkg)) {
          ok = await _c.manageRimeAddon(pkg, true);
        } else {
          ok = await _c.installSchemePackage(pkg);
        }
      } catch (failure) {
        if (mounted) setState(() => _error = errorText(failure));
      }
    }
    if (!ok) {
      final slotError = pkg == 'wanxiang'
          ? _c.wanxiangError
          : pkg == 'easy_en'
          ? _c.addonError
          : _c.rimeAddons[pkg]?.error;
      if (mounted && _error == null && slotError != null) {
        setState(() => _error = slotError);
      }
      return;
    }
    if (_c.hasPendingSchemaSelectionPrompt) {
      _c.takePendingSchemaSelectionPrompt();
    }
    if (!mounted) return;
    final board = _keyboard;
    final currentVariant = board.variants.isEmpty
        ? null
        : variantOf(board, targetKeyboardId);
    final nowCurrent = currentVariant?.current ?? board.current;
    await _switch(item, targetKeyboardId, nowCurrent);
  }

  ({SchemeJob? job, bool running, VoidCallback? cancel}) _installState(
    String pkg,
  ) {
    if (pkg.isEmpty) return (job: null, running: false, cancel: null);
    if (_addingBundled == pkg) {
      return (job: null, running: true, cancel: null);
    }
    if (pkg == 'wanxiang' && _c.isManagingWanxiang) {
      final percent = _c.wanxiangProgress?.percent ?? 0;
      return (
        job: percent > 0 ? downloadJob(percent) : null,
        running: true,
        cancel: null,
      );
    }
    if (pkg == 'easy_en' && _c.isManagingAddon) {
      final percent = _c.addonProgress?.percent ?? 0;
      return (
        job: percent > 0 ? downloadJob(percent) : null,
        running: true,
        cancel: null,
      );
    }
    if (_c.rimeAddons[pkg] case final slot?
        when _c.operation == slot.operation) {
      final percent = slot.progress?.percent ?? 0;
      return (
        job: percent > 0 || _c.canCancelDownload ? downloadJob(percent) : null,
        running: true,
        cancel: _c.canCancelDownload ? _c.cancelDownload : null,
      );
    }
    if (schemeDownload(_c, pkg) case final dl?) {
      final percent = _c.installProgress?.percent ?? 0;
      return (
        job: dl.job ?? (percent > 0 ? downloadJob(percent) : null),
        running: true,
        cancel: _c.canCancelDownload ? _c.cancelDownload : null,
      );
    }
    final deployLabel = _c.hasPackageDeployProgress
        ? _c.packageDeployLabel(pkg)
        : (_c.isDeploying && _c.deployingSchemeKey == pkg)
        ? AppStrings.deploying
        : null;
    if (deployLabel != null) {
      return (job: null, running: true, cancel: null);
    }
    return (job: null, running: false, cancel: null);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([_c, _c.progressListenable]),
    builder: (context, _) {
      final keyboard = _keyboard;
      final variant = keyboard.variants.isEmpty
          ? null
          : variantOf(keyboard, _variantId);
      final targetId = variant?.id ?? keyboard.id;
      final targetCurrent = variant?.current ?? keyboard.current;
      final schemas = variant?.recommendedSchemas ?? keyboard.recommendedSchemas;
      final items = resolveRecommendedSchemeItems(
        _c,
        schemas,
        targetKeyboardCurrent: targetCurrent,
      );
      final busy = _switchingKey != null || _addingBundled != null || _c.busy;
      final error = _error ?? _c.packageError ?? _c.installError;

      return DialogPane(
        title: '${keyboard.name} · 推荐方案',
        onClose: () => Navigator.pop(context),
        child: Column(
          key: ValueKey('recommended-schemes-dialog-${keyboard.id}'),
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s12,
          children: [
            if (keyboard.variants.isNotEmpty)
              Segmented<String>(
                key: ValueKey('recommended-schemes-variants-${keyboard.id}'),
                label: '${keyboard.name}变体',
                full: true,
                options: {
                  for (final item in keyboard.variants) item.id: item.name,
                },
                value: variant?.id,
                onChanged: (next) => setState(() => _variantId = next),
              ),
            if (error != null)
              NoticeBanner(
                tone: Tone.error,
                title: error,
                onDismiss: _error == null
                    ? null
                    : () => setState(() => _error = null),
              ),
            Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (index, item) in items.indexed)
                  _SchemeItemRow(
                    key: ValueKey(
                      'recommended-item-${item.packageKey}-${item.schemaId}',
                    ),
                    item: item,
                    showDivider: index > 0,
                    switching:
                        _switchingKey == '${item.packageKey}:${item.schemaId}',
                    installState: _installState(item.packageKey),
                    busy: busy,
                    onSwitch: () => unawaited(
                      _switch(item, targetId, targetCurrent),
                    ),
                    onInstall: () => unawaited(
                      _install(item, targetId, targetCurrent),
                    ),
                  ),
              ],
            ),
          ],
        ),
      );
    },
  );
}

class _SchemeItemRow extends StatelessWidget {
  const _SchemeItemRow({
    super.key,
    required this.item,
    required this.showDivider,
    required this.switching,
    required this.installState,
    required this.busy,
    required this.onSwitch,
    required this.onInstall,
  });

  final RecommendedSchemeItem item;
  final bool showDivider;
  final bool switching;
  final ({SchemeJob? job, bool running, VoidCallback? cancel}) installState;
  final bool busy;
  final VoidCallback onSwitch;
  final VoidCallback onInstall;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final Widget trailing;
    if (item.inUse) {
      trailing = const StatusBadge('使用中', tone: Tone.accent);
    } else if (switching) {
      trailing = const AppButton('切换', busy: true, onPress: null);
    } else if (installState.running) {
      if (installState.cancel case final cancel?) {
        trailing = AppButton(
          AppStrings.cancel,
          icon: AppIcons.x,
          onPress: cancel,
        );
      } else {
        trailing = const AppButton(
          AppStrings.installing,
          busy: true,
          onPress: null,
        );
      }
    } else if (item.installed) {
      trailing = AppButton(
        '切换',
        key: ValueKey('recommended-switch-${item.packageKey}-${item.schemaId}'),
        semanticsLabel: '切换为 ${item.itemName}',
        onPress: busy ? null : onSwitch,
      );
    } else if (item.installable) {
      trailing = _OutlinedActionButton(
        '安装',
        key: ValueKey(
          'recommended-install-${item.packageKey}-${item.schemaId}',
        ),
        semanticsLabel: '安装 ${item.packageName}',
        onPress: busy ? null : onInstall,
      );
    } else {
      trailing = const SizedBox.shrink();
    }

    return Container(
      padding: const EdgeInsets.symmetric(vertical: AppSpace.s12),
      decoration: showDivider
          ? BoxDecoration(
              border: Border(top: BorderSide(color: palette.line)),
            )
          : null,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s8,
        children: [
          Row(
            spacing: AppSpace.s12,
            children: [
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: AppSpace.s2,
                  children: [
                    if (item.packageName.isNotEmpty)
                      Text(
                        item.packageName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppType.caption.copyWith(color: palette.muted),
                      ),
                    Text(
                      item.itemName,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: AppType.title,
                    ),
                  ],
                ),
              ),
              trailing,
            ],
          ),
          if (installState.job case final job?)
            AppProgress(label: job.label, value: job.value),
        ],
      ),
    );
  }
}

/// Outlined button matching the approved `安装` look in `items.png`.
class _OutlinedActionButton extends StatelessWidget {
  const _OutlinedActionButton(
    this.label, {
    super.key,
    required this.semanticsLabel,
    required this.onPress,
  });

  final String label;
  final String semanticsLabel;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final radius = density.controlRadius;
    return Pressable(
      label: semanticsLabel,
      radius: radius,
      onPress: onPress,
      builder: (context, state) {
        final off = state == PressState.disabled;
        final ink = off ? palette.unselected : palette.ink;
        return AnimatedContainer(
          duration: AppMotion.of(context, AppMotion.fast),
          curve: AppMotion.ease,
          constraints: BoxConstraints(minHeight: density.control),
          padding: EdgeInsets.symmetric(
            horizontal: density.isTouch ? AppSpace.s16 : AppSpace.s12,
          ),
          decoration: AppDecoration(
            color: switch (state) {
              PressState.pressed => palette.controlPress,
              PressState.hovered => palette.hover,
              _ => null,
            },
            border: off ? palette.line : palette.controlBorder,
            radius: radius,
          ),
          child: Center(
            widthFactor: 1,
            child: Text(
              label,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: AppType.strong.copyWith(color: ink),
            ),
          ),
        );
      },
    );
  }
}
