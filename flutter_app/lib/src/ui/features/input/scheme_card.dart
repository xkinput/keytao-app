import 'package:forui/forui.dart' show FTooltip;
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/controls.dart' show touchSlop;
import '../../schema_logo.dart' show SchemaLogo;
import 'scheme_view.dart';

/// A package of the library: a card with a pointer, a line of the list on
/// touch.
class SchemeCard extends StatelessWidget {
  const SchemeCard({super.key, required this.controller, required this.view});
  final AppController controller;

  /// Reads the state again while the menu lies open as a sheet.
  final SchemeView Function(BuildContext context) view;

  @override
  Widget build(BuildContext context) {
    final view = this.view(context);
    final touch = AppDensity.of(context).isTouch;
    return _PackageMenu(
      key: ValueKey('scheme-package-${view.schemeKey}'),
      controller: controller,
      schemeKey: view.schemeKey,
      name: view.name,
      groups: view.menu,
      read: () => this.view(context).menu,
      builder: (context, more) => touch
          ? _SchemeLine(controller: controller, view: view, more: more)
          : _SchemeBox(controller: controller, view: view, more: more),
    );
  }
}

/// Whether 当前方案 is about this one, ready to type or not.
bool _isCurrent(AppController c, SchemeView view) =>
    c.activeSchemeDownloaded && c.activeSchemeKey == view.schemeKey;

class _SchemeBox extends StatelessWidget {
  const _SchemeBox({required this.controller, required this.view, this.more});
  final AppController controller;
  final SchemeView view;
  final Widget? more;

  @override
  Widget build(BuildContext context) => AppCard(
    look: _isCurrent(controller, view) ? CardLook.selected : CardLook.plain,
    children: [
      Row(
        children: [
          _Tile(controller: controller, view: view),
          const SizedBox(width: AppSpace.s12),
          Expanded(
            child: _Title(
              view: view,
              below: [
                if (view.caption(full: true) case final text?) _Caption(text),
              ],
            ),
          ),
          // The dots end where the text of the card does.
          if (more case final more?)
            Transform.translate(
              offset: const Offset(AppSpace.s8, 0),
              child: more,
            ),
        ],
      ),
      for (final error in view.errors)
        Semantics(
          liveRegion: true,
          child: SelectionArea(
            child: Text(
              error,
              style: AppType.caption.copyWith(
                color: AppPalette.of(context).error,
              ),
            ),
          ),
        ),
      ConstrainedBox(
        constraints: BoxConstraints(minHeight: AppDensity.of(context).control),
        child: view.job == null
            ? Wrap(
                alignment: WrapAlignment.spaceBetween,
                runAlignment: WrapAlignment.center,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: AppSpace.s8,
                runSpacing: AppSpace.s8,
                children: [
                  if (view.actions.isNotEmpty)
                    ActionBar(children: _buttons(view)),
                  if (view.badges.isNotEmpty) _Badges(view.badges),
                ],
              )
            : Row(
                spacing: AppSpace.s8,
                children: [
                  Expanded(child: _job(view.job!)),
                  ..._buttons(view),
                ],
              ),
      ),
    ],
  );
}

/// Room in a line for a tile, a name of six characters and its [buttons].
bool lineHasRoom(BuildContext context, BoxConstraints box, {int buttons = 1}) =>
    box.maxWidth >=
    52 + 48 * buttons + MediaQuery.textScalerOf(context).scale(160);

class _SchemeLine extends StatelessWidget {
  const _SchemeLine({required this.controller, required this.view, this.more});
  final AppController controller;
  final SchemeView view;
  final Widget? more;

  @override
  Widget build(BuildContext context) {
    final line = Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpace.s16,
        AppSpace.s12,
        AppSpace.s4,
        AppSpace.s12,
      ),
      child: LayoutBuilder(
        builder: (context, box) => _content(
          context,
          wide: lineHasRoom(
            context,
            box,
            buttons: view.actions.length > 1 ? view.actions.length : 1,
          ),
        ),
      ),
    );
    if (!_isCurrent(controller, view)) return line;
    final palette = AppPalette.of(context);
    return DecoratedBox(
      decoration: AppDecoration(gradient: palette.softFill),
      child: PaletteScope(palette: palette.onGlass, child: line),
    );
  }

  Widget _content(BuildContext context, {required bool wide}) {
    // 使用中 takes the place of the button.
    final alone = view.inUse && view.actions.isEmpty;
    final badges = [...view.badges];
    if (alone) badges.remove(inUseBadge);
    final caption = view.caption(full: false);
    final end = [if (alone) _Badge(inUseBadge), ..._buttons(view, short: true)];
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s4,
      children: [
        Row(
          children: [
            _Tile(controller: controller, view: view),
            const SizedBox(width: AppSpace.s12),
            Expanded(
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 44),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  heightFactor: 1,
                  child: _Title(
                    view: view,
                    below: [
                      if (view.job case final job?)
                        _job(job)
                      else if (badges.isNotEmpty || caption != null)
                        ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 20),
                          child: Align(
                            alignment: AlignmentDirectional.centerStart,
                            heightFactor: 1,
                            child: Wrap(
                              spacing: AppSpace.s4,
                              runSpacing: AppSpace.s2,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                for (final badge in badges) _Badge(badge),
                                if (caption != null) _Caption(caption),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: AppSpace.s12),
            if (wide)
              for (final button in end) ...[
                button,
                const SizedBox(width: AppSpace.s4),
              ],
            more ?? SizedBox(width: AppDensity.of(context).control),
          ],
        ),
        if (!wide && end.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(
              left: 40 + AppSpace.s12,
              right: AppSpace.s12,
            ),
            child: ActionBar(children: end),
          ),
        for (final error in view.errors)
          Padding(
            padding: const EdgeInsets.only(right: AppSpace.s12),
            child: Semantics(
              liveRegion: true,
              child: SelectionArea(
                child: Text(
                  error,
                  style: AppType.caption.copyWith(
                    color: AppPalette.of(context).error,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

Widget _job(SchemeJob job) => AppProgress(label: job.label, value: job.value);

/// In a [short] line the first of two buttons shows only its icon.
List<Widget> _buttons(SchemeView view, {bool short = false}) => [
  for (final (index, action) in view.actions.indexed)
    if (short && index == 0 && view.actions.length > 1)
      AppIconButton(
        action.icon,
        label: '${action.label}，${view.name}',
        rank: ButtonRank.secondary,
        busy: action.busy,
        onPress: action.onPress,
      )
    else
      AppButton(
        action.label,
        icon: short ? null : action.icon,
        semanticsLabel: '${action.label}，${view.name}',
        busy: action.busy,
        onPress: action.onPress,
      ),
];

const _schemeMarks = {
  'keytao': '键道',
  'xmjd': '星猫',
  'xmjd-feiding': '星猫',
  'txjx': '天行',
};

class _Tile extends StatelessWidget {
  const _Tile({required this.controller, required this.view});
  final AppController controller;
  final SchemeView view;

  @override
  Widget build(BuildContext context) {
    if (view.schemeKey == 'keytao' ||
        controller.effectiveSchemeLogoPath(view.schemeKey) == null) {
      return IconTile.text(
        _schemeMarks[view.schemeKey] ?? view.name.characters.first,
      );
    }
    return SizedBox.square(
      dimension: 40,
      child: Center(
        child: ClipRRect(
          borderRadius: BorderRadius.circular(AppRadius.sm),
          child: SchemaLogo(
            controller: controller,
            size: 36,
            schemeKey: view.schemeKey,
            appLogoFallback: false,
          ),
        ),
      ),
    );
  }
}

/// The name with what stands [below] it. With several versions both are the
/// button of their menu.
class _Title extends StatelessWidget {
  const _Title({required this.view, required this.below});
  final SchemeView view;
  final List<Widget> below;

  @override
  Widget build(BuildContext context) {
    final variants = view.variants;
    if (variants == null) return _text();
    return VariantMenu(variants: variants, name: view.name, child: _text());
  }

  Widget _text() => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Row(
        mainAxisSize: MainAxisSize.min,
        spacing: AppSpace.s4,
        children: [
          Flexible(
            child: Text(
              view.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppType.title,
            ),
          ),
          if (view.variants != null)
            const Icon(AppIcons.chevronDown, size: AppIconSize.small),
        ],
      ),
      ...below,
    ],
  );
}

/// The title of a card whose versions share it. [child] is what to press.
class VariantMenu extends StatelessWidget {
  const VariantMenu({
    super.key,
    required this.variants,
    required this.name,
    required this.child,
  });
  final SchemeVariants variants;
  final String name;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final onSelect = variants.onSelect;
    return AppMenu(
      groups: [
        [
          for (final MapEntry(:key, :value) in variants.options.entries)
            MenuEntry(
              value,
              checked: key == variants.selected,
              onPress: onSelect == null
                  ? null
                  : () {
                      if (key != variants.selected) onSelect(key);
                    },
            ),
        ],
      ],
      trigger:
          (context, {required open, required toggle, required focusNode}) =>
              Pressable(
                key: variants.key,
                label: '切换版本，$name',
                radius: AppRadius.xs,
                bounce: false,
                expanded: open,
                focusNode: focusNode,
                onPress: onSelect == null ? null : toggle,
                builder: (context, _) => ConstrainedBox(
                  constraints: BoxConstraints(
                    minHeight:
                        AppDensity.of(context).control +
                        touchSlop(context).vertical,
                  ),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    heightFactor: 1,
                    child: child,
                  ),
                ),
              ),
    );
  }
}

class _Caption extends StatelessWidget {
  const _Caption(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Text(
    text,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: AppType.caption
        .merge(AppType.tabular)
        .copyWith(color: AppPalette.of(context).muted),
  );
}

class _Badge extends StatelessWidget {
  const _Badge(this.badge);
  final SchemeBadge badge;

  @override
  Widget build(BuildContext context) =>
      StatusBadge(badge.label, tone: badge.tone, icon: badge.icon);
}

class _Badges extends StatelessWidget {
  const _Badges(this.badges);
  final List<SchemeBadge> badges;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: AppSpace.s8,
    runSpacing: AppSpace.s4,
    children: [for (final badge in badges) _Badge(badge)],
  );
}

/// The "…" button. A right click anywhere on the package opens the same menu,
/// and on a phone a long menu opens as a sheet.
class _PackageMenu extends StatefulWidget {
  const _PackageMenu({
    super.key,
    required this.controller,
    required this.schemeKey,
    required this.name,
    required this.groups,
    required this.read,
    required this.builder,
  });
  final AppController controller;
  final String schemeKey;
  final String name;
  final List<List<MenuEntry>> groups;
  final List<List<MenuEntry>> Function() read;
  final Widget Function(BuildContext context, Widget? more) builder;

  @override
  State<_PackageMenu> createState() => _PackageMenuState();
}

class _PackageMenuState extends State<_PackageMenu> {
  /// Of the [AppMenu] below, which has no controller to hand in.
  VoidCallback? _toggle;
  Route<void>? _sheetRoute;
  bool _closingSheet = false;

  String get _label => '更多操作，${widget.name}';

  void _closeSheet() {
    final route = _sheetRoute;
    if (route == null || _closingSheet) return;
    _closingSheet = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _closingSheet = false;
      if (_sheetRoute == route) _sheetRoute = null;
      if (!route.isActive) return;
      if (route.isCurrent) {
        route.navigator?.pop();
      } else {
        route.navigator?.removeRoute(route);
      }
    });
  }

  @override
  void dispose() {
    _closeSheet();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final entries = widget.groups.expand((group) => group).length;
    if (entries == 0) return widget.builder(context, null);
    final sheet =
        entries > 4 &&
        AppDensity.of(context).isTouch &&
        WidthClass.of(context) == WidthClass.compact;
    if (sheet) _toggle = _openSheet;
    return GestureDetector(
      onSecondaryTap: () => _toggle?.call(),
      child: widget.builder(
        context,
        sheet
            ? AppIconButton(
                AppIcons.dots,
                label: _label,
                // A slow touch opens it too.
                expanded: false,
                onPress: _openSheet,
              )
            : AppMenu(
                groups: widget.groups,
                trigger:
                    (
                      context, {
                      required open,
                      required toggle,
                      required focusNode,
                    }) {
                      _toggle = toggle;
                      return AppIconButton(
                        AppIcons.dots,
                        label: _label,
                        expanded: open,
                        focusNode: focusNode,
                        onPress: toggle,
                      );
                    },
              ),
      ),
    );
  }

  void _openSheet() {
    showAppDialog<void>(
      context,
      builder: (sheet) {
        _sheetRoute = ModalRoute.of(sheet);
        return ListenableBuilder(
          listenable: widget.controller,
          builder: (_, _) {
            if (!mounted) {
              _closeSheet();
              return const SizedBox.shrink();
            }
            return DialogPane(
              title: widget.name,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: AppSpace.s16,
                children: [
                  for (final group in widget.read())
                    if (group.isNotEmpty)
                      SettingGroup(
                        children: [
                          for (final entry in group) _line(sheet, entry),
                        ],
                      ),
                ],
              ),
            );
          },
        );
      },
    ).whenComplete(() {
      _sheetRoute = null;
      _closingSheet = false;
    });
  }

  Widget _line(BuildContext sheet, MenuEntry entry) {
    final onPress = entry.onPress;
    if (onPress == null) {
      final tile = SettingTile(
        label: entry.label,
        icon: entry.icon,
        enabled: false,
      );
      if (entry.label == '隐藏方案' &&
          widget.controller.isSchemeDeployed(widget.schemeKey)) {
        const reason = '已部署的方案不能隐藏';
        return Semantics(
          label: '${entry.label}，$reason',
          excludeSemantics: true,
          child: FTooltip(
            tipBuilder: (_, _) => const ExcludeSemantics(child: Text(reason)),
            child: tile,
          ),
        );
      }
      return tile;
    }
    final line = SettingTile.action(
      label: entry.label,
      icon: entry.icon,
      danger: entry.danger,
      chevron: entry.checked == true,
      endIcon: AppIcons.check,
      onPress: () {
        _sheetRoute = null;
        Navigator.pop(sheet);
        onPress();
      },
    );
    return entry.checked == null
        ? line
        : MergeSemantics(
            child: Semantics(checked: entry.checked, child: line),
          );
  }
}
