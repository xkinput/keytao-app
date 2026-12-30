import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app/controller.dart';
import '../app/options.dart';
import '../platform/window_actions.dart';
import '../rust/api/types.dart';
import 'components/components.dart';
import 'shell_frame.dart';

class AppMenus extends StatelessWidget {
  const AppMenus({
    super.key,
    required this.child,
    required this.platform,
    this.controller,
  });
  final Widget child;
  final BridgePlatform platform;
  final AppController? controller;
  @override
  Widget build(BuildContext context) {
    final pages =
        controller?.visiblePages ??
        [
          AppPage.input,
          AppPage.skin,
          AppPage.market,
          AppPage.library,
          AppPage.ai,
          AppPage.settings,
          if (platform != BridgePlatform.ios && platform != BridgePlatform.android)
            AppPage.about,
        ];
    if (platform != BridgePlatform.macOs) {
      final usesCommand = platform == BridgePlatform.ios;
      return CallbackShortcuts(
        bindings: {
          for (final (index, page) in pages.indexed)
            CharacterActivator(
              '${index + 1}',
              meta: usesCommand,
              control: !usesCommand,
            ): () {
              if (controller case final controller?) goToPage(controller, page);
            },
        },
        child: Focus(autofocus: true, child: child),
      );
    }
    return PlatformMenuBar(
      menus: [
        PlatformMenu(
          label: 'KeyTao',
          menus: [
            for (final type in const [
              PlatformProvidedMenuItemType.about,
              PlatformProvidedMenuItemType.hide,
              PlatformProvidedMenuItemType.quit,
            ])
              if (PlatformProvidedMenuItem.hasMenu(type))
                PlatformProvidedMenuItem(type: type),
          ],
        ),
        const PlatformMenu(
          label: '编辑',
          menus: [
            PlatformMenuItem(
              label: '拷贝',
              shortcut: SingleActivator(LogicalKeyboardKey.keyC, meta: true),
              onSelectedIntent: CopySelectionTextIntent.copy,
            ),
            PlatformMenuItem(
              label: '粘贴',
              shortcut: SingleActivator(LogicalKeyboardKey.keyV, meta: true),
              onSelectedIntent: PasteTextIntent(SelectionChangedCause.toolbar),
            ),
            PlatformMenuItem(
              label: '全选',
              shortcut: SingleActivator(LogicalKeyboardKey.keyA, meta: true),
              onSelectedIntent: SelectAllTextIntent(
                SelectionChangedCause.toolbar,
              ),
            ),
          ],
        ),
        PlatformMenu(
          label: '显示',
          menus: [
            for (final page in pages)
              PlatformMenuItem(
                label: page.title,
                shortcut: CharacterActivator(
                  '${pages.indexOf(page) + 1}',
                  meta: true,
                ),
                onSelected: controller == null
                    ? null
                    : () => goToPage(controller!, page),
              ),
          ],
        ),
        PlatformMenu(
          label: '窗口',
          menus: [
            PlatformMenuItemGroup(
              members: [
                PlatformMenuItem(
                  label: '关闭窗口',
                  shortcut: closeWindowShortcutFor(BridgePlatform.macOs),
                  onSelected: () => unawaited(closeCurrentWindow()),
                ),
              ],
            ),
            for (final type in const [
              PlatformProvidedMenuItemType.minimizeWindow,
              PlatformProvidedMenuItemType.zoomWindow,
              PlatformProvidedMenuItemType.arrangeWindowsInFront,
            ])
              if (PlatformProvidedMenuItem.hasMenu(type))
                PlatformProvidedMenuItem(type: type),
          ],
        ),
      ],
      child: child,
    );
  }
}

class AppErrorPresenter extends StatefulWidget {
  const AppErrorPresenter({
    super.key,
    required this.controller,
    required this.child,
  });
  final AppController controller;
  final Widget child;
  @override
  State<AppErrorPresenter> createState() => _AppErrorPresenterState();
}

class _AppErrorPresenterState extends State<AppErrorPresenter> {
  String? _observed;
  String? _pending;
  bool _showing = false;
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_errorChanged);
    _errorChanged();
  }

  void _errorChanged() {
    if (widget.controller.info.platform != BridgePlatform.macOs) return;
    final error = widget.controller.unhandledError;
    if (_observed == error) return;
    _observed = error;
    _pending = error;
    if (error != null) _present();
  }

  void _present() {
    if (_showing) return;
    _showing = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final error = _pending;
      _pending = null;
      if (error != null) {
        await showAppDialog<void>(
          context,
          builder: (context) => DialogPane(
            title: '操作失败',
            actions: [
              AppButton(
                '好',
                rank: ButtonRank.primary,
                autofocus: true,
                onPress: () => Navigator.pop(context),
              ),
            ],
            child: SelectionArea(child: Text(error)),
          ),
        );
      }
      _showing = false;
      if (mounted && _pending != null) _present();
    });
  }

  @override
  void dispose() {
    widget.controller.removeListener(_errorChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
