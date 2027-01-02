import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../cloud_consent_dialog.dart';
import '../../cloud_sync_format.dart';
import '../../components/components.dart';
import '../ai/plans.dart';

/// Shows the cloud sync list for `我的主题` (`kind == 'theme'`) or `我的键盘`
/// (`kind == 'keyboard'`). Renders as a dialog on wide windows and a full page
/// on phones.
Future<void> showCloudItemsDialog(
  BuildContext context,
  AppController controller, {
  required String kind,
}) => showAppDialog<void>(
  context,
  fullPage: true,
  builder: (_) => CloudItemsPane(controller: controller, kind: kind),
);

/// List content for `我的主题` / `我的键盘`.
class CloudItemsPane extends StatefulWidget {
  const CloudItemsPane({
    super.key,
    required this.controller,
    required this.kind,
  });

  final AppController controller;
  final String kind;

  @override
  State<CloudItemsPane> createState() => _CloudItemsPaneState();
}

class _CloudItemsPaneState extends State<CloudItemsPane> {
  List<CloudItemDto>? _items;
  bool _loading = true;
  String? _error;
  final Set<String> _busyKeys = {};

  AppController get c => widget.controller;
  bool get _isTheme => widget.kind == 'theme';
  String get _title => _isTheme ? '我的主题' : '我的键盘';
  String get _noun => _isTheme ? '主题' : '键盘';

  @override
  void initState() {
    super.initState();
    _items = c.cloudItemsFor(widget.kind);
    if (_items != null) _loading = false;
    c.addListener(_onControllerChanged);
    unawaited(_reload());
  }

  @override
  void didUpdateWidget(covariant CloudItemsPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
    }
    if (oldWidget.controller != widget.controller ||
        oldWidget.kind != widget.kind) {
      _items = c.cloudItemsFor(widget.kind);
      unawaited(_reload());
    }
  }

  @override
  void dispose() {
    c.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final latest = c.cloudItemsFor(widget.kind);
    if (latest != null && !identical(latest, _items)) {
      setState(() {
        _items = latest;
        _loading = false;
      });
    }
  }

  Future<void> _reload() async {
    if (_items == null && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final loaded = await c.loadCloudItems(widget.kind);
      if (!mounted) return;
      setState(() {
        _items = loaded;
        _loading = false;
        _error = null;
      });
    } catch (failure) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = errorText(failure);
      });
    }
  }

  void _replaceItem(CloudItemDto updated) {
    final current = _items;
    if (current == null) return;
    _items = [
      for (final item in current) item.key == updated.key ? updated : item,
    ];
  }

  Future<void> _explainFull() async {
    final highest = c.isHighestCloudPlan;
    final upgrade = await showAppDialog<bool>(
      context,
      alert: true,
      builder: (dialogContext) => DialogPane(
        title: '云端$_noun已存满',
        actions: [
          AppButton(
            highest ? '知道了' : '关闭',
            onPress: () => Navigator.pop(dialogContext, false),
          ),
          if (!highest)
            AppButton(
              '升级',
              rank: ButtonRank.primary,
              onPress: () => Navigator.pop(dialogContext, true),
            ),
        ],
        child: const Text('已存满，新加的只留在本机。'),
      ),
    );
    if (upgrade == true && mounted) {
      unawaited(showAiSubscriptionDialog(context, c));
    }
  }

  /// The core refuses every upload before the account has agreed to cloud sync,
  /// so a switch turned on asks for it instead of failing.
  Future<bool> _ensureConsent() async {
    final state = c.inputMemoryState;
    if (state == null || (state.consent != 'ask' && state.consent != 'no')) {
      return true;
    }
    final counts = await c.loadLocalCloudItemCounts();
    if (!mounted) return false;
    final allow = await showCloudConsentDialog(
      context,
      otherAccount: state.otherAccount,
      memoryCount: state.localCount,
      themesCount: counts.themes,
      keyboardsCount: counts.keyboards,
    );
    if (allow != true || !mounted) return false;
    if (await c.answerCloudConsent(true)) return mounted;
    if (mounted) setState(() => _error = c.inputMemoryError);
    return false;
  }

  Future<void> _toggleSync(CloudItemDto item, bool next) async {
    if (_busyKeys.contains(item.key)) return;
    if (next) {
      setState(() => _busyKeys.add(item.key));
      final allowed = await _ensureConsent();
      if (!mounted) return;
      setState(() => _busyKeys.remove(item.key));
      if (!allowed) return;
    }
    if (next && item.state == 'full') {
      await _explainFull();
      return;
    }
    if (!next) {
      final ok = await confirm(
        context,
        title: '从云端移除「${item.name}」？',
        text: '本机的不受影响。',
        ok: '移除',
        danger: true,
      );
      if (!ok || !mounted) return;
    }
    setState(() {
      _busyKeys.add(item.key);
      _error = null;
    });
    try {
      final updated = await c.setCloudItemSynced(widget.kind, item.key, next);
      if (!mounted) return;
      setState(() {
        final latest = c.cloudItemsFor(widget.kind);
        if (latest != null) {
          _items = latest;
        } else {
          _replaceItem(updated);
        }
      });
      if (next && updated.state == 'full') {
        await _explainFull();
      }
    } catch (failure) {
      if (!mounted) return;
      if (next && AppController.isCloudLimitError(failure)) {
        await _explainFull();
      } else {
        setState(() => _error = errorText(failure));
      }
    } finally {
      if (mounted) setState(() => _busyKeys.remove(item.key));
    }
  }

  Future<void> _download(CloudItemDto item) async {
    if (_busyKeys.contains(item.key)) return;
    setState(() {
      _busyKeys.add(item.key);
      _error = null;
    });
    try {
      final updated = await c.downloadCloudItem(widget.kind, item.key);
      if (!mounted) return;
      setState(() => _replaceItem(updated));
    } catch (failure) {
      if (!mounted) return;
      setState(() => _error = errorText(failure));
    } finally {
      if (mounted) setState(() => _busyKeys.remove(item.key));
    }
  }

  Future<void> _deleteCloudOnly(CloudItemDto item) async {
    if (_busyKeys.contains(item.key)) return;
    final ok = await confirm(
      context,
      title: '删除云端的「${item.name}」？',
      text: '删除后无法找回。',
      ok: '删除',
      danger: true,
    );
    if (!ok || !mounted) return;
    setState(() {
      _busyKeys.add(item.key);
      _error = null;
    });
    try {
      await c.deleteCloudItem(widget.kind, item.key);
      if (!mounted) return;
      setState(() {
        _items = [
          for (final entry in _items ?? const <CloudItemDto>[])
            if (entry.key != item.key || entry.local) entry,
        ];
      });
    } catch (failure) {
      if (!mounted) return;
      setState(() => _error = errorText(failure));
    } finally {
      if (mounted) setState(() => _busyKeys.remove(item.key));
    }
  }

  String _subtitle(CloudItemDto item) {
    final parts = <String>[
      switch (item.state) {
        'synced' => '已同步',
        'changed' => '等待同步',
        'off' => '只在本机',
        'full' => '已存满，只在本机',
        'cloudOnly' => '云端有，本机没有',
        _ => item.state,
      },
    ];
    if (item.state == 'synced' || item.state == 'changed') {
      final time = formatCloudSyncTime(item.updatedAt);
      if (time != null) parts.add(time);
    }
    if (item.hasImage) {
      parts.add(
        item.size > BigInt.zero
            ? '含背景图 ${formatLogBytes(item.size)}'
            : '含背景图',
      );
    }
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    return DialogPane(
      title: _title,
      onClose: () => Navigator.pop(context),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s16,
        children: [
          if (_error case final error?)
            NoticeBanner(
              tone: Tone.error,
              title: error,
              actions: [AppButton('重试', onPress: _reload)],
            ),
          if (_loading && items == null)
            const Skeleton(lines: 3, label: '正在读取云端列表')
          else if (items == null || items.isEmpty)
            EmptyState(
              icon: _isTheme ? AppIcons.palette : AppIcons.keyboard,
              title: _isTheme ? '还没有自定义主题。' : '还没有自定义键盘。',
            )
          else
            SettingGroup(
              children: [for (final item in items) _buildRow(item)],
            ),
        ],
      ),
    );
  }

  Widget _buildRow(CloudItemDto item) {
    final busy = _busyKeys.contains(item.key);
    final subtitle = _subtitle(item);
    final tone = item.state == 'full' ? Tone.warning : null;
    if (item.state == 'cloudOnly') {
      return SettingTile(
        key: ValueKey('cloud-item-${item.key}'),
        label: item.name,
        description: subtitle,
        control: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: AppSpace.s8,
          children: [
            AppButton(
              '下载',
              key: ValueKey('cloud-item-download-${item.key}'),
              semanticsLabel: '下载${item.name}',
              busy: busy,
              onPress: busy ? null : () => unawaited(_download(item)),
            ),
            AppIconButton(
              AppIcons.trash,
              key: ValueKey('cloud-item-delete-${item.key}'),
              label: '删除云端的${item.name}',
              onPress: busy ? null : () => unawaited(_deleteCloudOnly(item)),
            ),
          ],
        ),
      );
    }
    return SettingTile(
      key: ValueKey('cloud-item-${item.key}'),
      label: item.name,
      description: subtitle,
      descriptionTone: tone,
      control: AppSwitch(
        key: ValueKey('cloud-item-switch-${item.key}'),
        label: '同步${item.name}',
        value: item.state != 'full' && item.synced,
        onChanged: busy
            ? null
            : (value) => unawaited(_toggleSync(item, value)),
      ),
    );
  }
}
