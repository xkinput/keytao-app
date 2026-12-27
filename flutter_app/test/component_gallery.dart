import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/shell_frame.dart'
    show AccountAiDot, ShellFrame, openSubPage;
import 'package:keytao/src/ui/theme.dart';

/// Every component once, in the order of the prototype's demo page, with
/// stand-ins for the parts of the shell.
class ComponentGallery extends StatefulWidget {
  const ComponentGallery({
    super.key,
    this.controller,
    this.loading = false,
    this.signedIn = false,
  });

  /// When set (parity screenshots), wraps the gallery in the real [ShellFrame].
  final AppController? controller;
  final bool loading, signedIn;

  @override
  State<ComponentGallery> createState() => ComponentGalleryState();
}

/// The gallery as an App of its own.
Widget galleryApp({
  Brightness brightness = Brightness.light,
  required bool phone,
  bool glass = true,
  Widget home = const ComponentGallery(),
}) => KeyTaoTheme(
  platform: phone ? BridgePlatform.ios : BridgePlatform.macOs,
  scheme: brightness == Brightness.dark
      ? UiColorSchemeDto.dark
      : UiColorSchemeDto.light,
  glass: glass,
  home: home,
);

class ComponentGalleryState extends State<ComponentGallery> {
  final _collapse = ValueNotifier(0.0);
  final _try = TextEditingController();
  final _mail = TextEditingController(text: 'keytao@');
  final _repo = TextEditingController();
  final _branch = TextEditingController(text: 'main');
  final _filters = {'我的', '键道'};
  bool _vertical = false, _auto = true, _cloud = false;
  int _count = 6;
  double _size = 18;
  late bool loading = widget.loading;

  @override
  void dispose() {
    _collapse.dispose();
    for (final field in [_try, _mail, _repo, _branch]) {
      field.dispose();
    }
    super.dispose();
  }

  void toast() => showToast(context, '已复制链接');
  void reload() => setState(() => loading = !loading);

  Future<void> changes() {
    final page = PageScaffold(
      title: '更新内容',
      onBack: () => Navigator.pop(context),
      form: true,
      actions: [AppButton('复制', icon: AppIcons.copy, onPress: toast)],
      children: [
        SettingGroup(
          title: '2026.09.26',
          children: [
            for (final label in const ['新增 128 个词条', '修正 6 处编码', '调整重码顺序'])
              SettingTile(
                leading: Builder(
                  builder: (context) => Icon(
                    AppIcons.check,
                    size: 16,
                    color: AppPalette.of(context).muted,
                  ),
                ),
                label: label,
              ),
          ],
        ),
      ],
    );
    if (widget.controller case final controller?) {
      return openSubPage(context, controller, (_) => page);
    }
    return Navigator.of(context).push(
      PageRouteBuilder<void>(
        pageBuilder: (context, _, _) => _framed(page, bar: false),
      ),
    );
  }

  Future<void> ask() async {
    if (await confirm(
          context,
          title: '卸载键道6？',
          text: '方案文件会被删除，自造词会保留。',
          ok: '卸载',
          danger: true,
        ) &&
        mounted) {
      showToast(context, '已卸载');
    }
  }

  Future<void> dialog() => showAppDialog<void>(
    context,
    large: true,
    builder: (context) {
      var mirror = 'gitee', words = false;
      return StatefulBuilder(
        builder: (context, setState) => DialogPane(
          title: '从 Git 添加方案',
          actions: [
            AppButton('取消', onPress: () => Navigator.pop(context)),
            AppButton(
              '添加',
              rank: ButtonRank.primary,
              onPress: () => showToast(context, '请填写仓库地址'),
            ),
          ],
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s16,
            children: [
              AppTextField(
                label: '仓库地址',
                placeholder: 'https://',
                controller: _repo,
              ),
              AppTextField(label: '分支', controller: _branch),
              AppSelect(
                label: '下载来源',
                showLabel: true,
                options: const {
                  'gitee': 'Gitee',
                  'github': 'GitHub',
                  'cdn': 'CDN',
                },
                value: mirror,
                onChanged: (value) => setState(() => mirror = value),
              ),
              Column(
                children: [
                  AppCheckbox(label: '键道6', value: true, onChanged: (_) {}),
                  AppCheckbox(
                    label: '键道6 词组',
                    description: '依赖键道6',
                    value: words,
                    onChanged: (value) => setState(() => words = value),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    },
  );

  List<List<MenuEntry>> get _menu => [
    [
      MenuEntry(
        '更新',
        icon: AppIcons.refresh,
        onPress: () => showToast(context, '已是最新版本'),
      ),
      MenuEntry('更新内容', icon: AppIcons.fileDescription, onPress: changes),
    ],
    [
      const MenuEntry('导出', icon: AppIcons.upload, onPress: null),
      MenuEntry('分享', icon: AppIcons.share, onPress: toast),
    ],
    [MenuEntry('卸载', icon: AppIcons.trash, danger: true, onPress: ask)],
  ];

  Widget _scheme(int index) {
    final (mark, name, version) = const [
      ('键', '键道6', '2026.09.26'),
      ('星', '星猫键道·顶功', null),
      ('天', '天行键', null),
      ('冰', '冰雪键道', null),
      ('万', '万象拼音·基础版', null),
    ][index];
    final on = index == 0, installed = index < 3;
    return AppCard(
      look: on ? CardLook.selected : CardLook.plain,
      leading: IconTile.text(mark),
      title: name,
      description: version,
      trailing: [if (on) const StatusBadge('使用中', tone: Tone.accent)],
      actions: [
        AppButton(
          on
              ? '更新'
              : installed
              ? '使用'
              : '下载',
          icon: on
              ? AppIcons.refresh
              : installed
              ? AppIcons.playerPlay
              : AppIcons.download,
          onPress: () {},
        ),
        AppMenuButton(label: '$name，更多', groups: _menu),
      ],
      children: [
        if (index == 4)
          Builder(
            builder: (context) => Text(
              '含语法模型，下载约 240 MB。',
              style: AppType.body.copyWith(color: AppPalette.of(context).muted),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final phone = WidthClass.of(context) == WidthClass.compact;
    final page = PageScaffold(
      title: '组件演示',
      actions: [
        if (phone) ...[
          AppButton(
            'Star',
            rank: ButtonRank.ghost,
            icon: AppIcons.star,
            iconColor: AppPalette.of(context).star,
            onPress: () {},
          ),
          AppIconButton(
            AppIcons.user,
            label: '账号',
            badge: widget.signedIn ? null : const AccountAiDot(),
            onPress: () {},
          ),
        ] else
          AppButton(
            'GitHub Star',
            icon: AppIcons.star,
            iconColor: AppPalette.of(context).star,
            onPress: () {},
          ),
      ],
      // The prototype has it as a section here, 32 above the next one.
      banner: Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: NoticeBanner(
          title: '同步完成',
          description: '云端与本机配置一致',
          actions: [AppButton('查看', onPress: () {})],
          onDismiss: () {},
        ),
      ),
      sticky: phone
          ? PreviewStage.keyboard(
              controls: [_reload],
              loading: loading,
              child: const _Keys(),
            )
          : PreviewStage.candidate(
              controls: [_reload],
              loading: loading,
              // Base gallery shows the un-overridden `base.css:195` offset.
              centerWaiting: false,
              child: _Panel(count: _count, size: _size, vertical: _vertical),
            ),
      children: [
        PageColumns(
          flex: const [7, 5],
          equal: true,
          children: [
            AppCard(
              look: CardLook.hero,
              title: '当前方案',
              trailing: const [StatusDot('运行正常', tone: Tone.success)],
              actions: [
                AppButton(
                  '部署',
                  icon: AppIcons.playerPlay,
                  rank: ButtonRank.primary,
                  onPress: toast,
                ),
                AppButton('同步', icon: AppIcons.refresh, onPress: () {}),
                AppMenuButton(label: '更多', groups: _menu),
              ],
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '键道6',
                      style: AppType.display,
                      strutStyle: AppType.displayStrut,
                    ),
                    Builder(
                      builder: (context) => Text(
                        'v2026.09.26',
                        style: AppType.body
                            .merge(AppType.tabular)
                            .copyWith(color: AppPalette.of(context).muted),
                      ),
                    ),
                  ],
                ),
              ],
            ),
            AppCard(
              icon: AppIcons.keyboard,
              title: '输入试打',
              children: [
                AppTextField(
                  label: '测试输入',
                  hideLabel: true,
                  lines: 3,
                  placeholder: '测试输入',
                  controller: _try,
                ),
              ],
            ),
          ],
        ),
        PageSection(
          title: '方案库',
          trailing: [
            AppIconButton(AppIcons.refresh, label: '刷新', onPress: () {}),
            AppButton(
              '添加方案',
              icon: AppIcons.plus,
              rank: ButtonRank.primary,
              onPress: dialog,
            ),
          ],
          children: [
            ActionBar(
              children: [
                for (final name in const ['我的', '键道', '拼音', '五笔'])
                  AppFilterChip(
                    label: name,
                    selected: _filters.contains(name),
                    onChanged: (on) => setState(
                      () => on ? _filters.add(name) : _filters.remove(name),
                    ),
                  ),
              ],
            ),
            Masonry(children: [for (var i = 0; i < 5; i++) _scheme(i)]),
          ],
        ),
        PageColumns(
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s24,
              children: [
                SettingGroup(
                  title: '输入与候选',
                  children: [
                    SettingTile(
                      label: '候选排列',
                      control: Segmented(
                        label: '候选排列',
                        options: const {false: '横排', true: '竖排'},
                        value: _vertical,
                        onChanged: (value) => setState(() => _vertical = value),
                      ),
                    ),
                    SettingTile(
                      label: '候选个数',
                      control: AppSelect(
                        label: '候选个数',
                        options: {for (var n = 3; n <= 9; n++) n: '$n 个'},
                        value: _count,
                        onChanged: (value) => setState(() => _count = value),
                      ),
                    ),
                    SettingTile.stacked(
                      below: AppSlider(
                        label: '候选字号',
                        value: _size,
                        min: 12,
                        max: 32,
                        format: (value) => '${value.round()} 号',
                        onChanged: (value) => setState(() => _size = value),
                      ),
                    ),
                    SettingTile(
                      label: '四码唯一自动上屏',
                      control: AppSwitch(
                        label: '四码唯一自动上屏',
                        value: _auto,
                        onChanged: (value) => setState(() => _auto = value),
                      ),
                    ),
                    SettingTile(
                      label: '云端联想',
                      description: '登录后可用',
                      enabled: widget.signedIn,
                      control: AppSwitch(
                        label: '云端联想',
                        value: _cloud,
                        onChanged: widget.signedIn
                            ? (value) => setState(() => _cloud = value)
                            : null,
                      ),
                    ),
                  ],
                ),
                SettingGroup(
                  title: '维护',
                  children: [
                    SettingTile.action(
                      icon: AppIcons.folderOpen,
                      label: '打开目录',
                      onPress: toast,
                    ),
                    SettingTile.action(
                      icon: AppIcons.fileDescription,
                      label: '更新内容',
                      description: '2026.09.26',
                      value: '3 项',
                      onPress: changes,
                    ),
                    SettingTile.action(
                      icon: AppIcons.trash,
                      label: '卸载',
                      danger: true,
                      chevron: false,
                      onPress: ask,
                    ),
                  ],
                ),
              ],
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s24,
              children: [
                const AppCard(
                  title: '状态',
                  children: [
                    _CardBar(
                      children: [
                        StatusBadge('本地'),
                        StatusBadge(
                          '会员',
                          tone: Tone.accent,
                          icon: AppIcons.sparkles,
                        ),
                        StatusBadge('已同步', tone: Tone.success),
                        StatusBadge('可更新', tone: Tone.warning),
                        StatusBadge('失败', tone: Tone.error),
                      ],
                    ),
                    AppProgress(label: '正在下载语法模型', value: .42),
                    AppProgress(label: '正在部署'),
                    Skeleton(),
                  ],
                ),
                NoticeBanner(
                  tone: Tone.error,
                  title: '部署失败',
                  description: '缺少词典 keytao.extended',
                  actions: [AppButton('重试', onPress: () {})],
                ),
                AppCard(
                  title: '按钮',
                  children: [
                    _CardBar(
                      children: [
                        AppButton(
                          '主要',
                          rank: ButtonRank.primary,
                          onPress: () {},
                        ),
                        AppButton('次要', onPress: () {}),
                        AppButton('文字', rank: ButtonRank.ghost, onPress: () {}),
                        AppButton('删除', rank: ButtonRank.danger, onPress: ask),
                        AppButton('部署中', busy: true, onPress: () {}),
                        const AppButton('不可用', onPress: null),
                        AppIconButton(
                          AppIcons.pin,
                          label: '固定',
                          toggled: true,
                          onPress: () {},
                        ),
                        AppIconButton(
                          AppIcons.copy,
                          label: '复制',
                          small: true,
                          onPress: () {},
                        ),
                      ],
                    ),
                  ],
                ),
                AppCard(
                  children: [
                    EmptyState(
                      icon: AppIcons.book,
                      title: '还没有自造词',
                      actions: [
                        AppButton('添加自造词', icon: AppIcons.plus, onPress: () {}),
                      ],
                    ),
                  ],
                ),
                AppTextField(
                  label: '邮箱',
                  icon: AppIcons.mail,
                  error: '邮箱格式不正确',
                  controller: _mail,
                ),
              ],
            ),
          ],
        ),
      ],
    );
    return _framed(page);
  }

  Widget _framed(Widget page, {bool bar = true}) {
    if (widget.controller case final controller?) {
      return ShellFrame(
        controller: controller,
        collapse: _collapse,
        child: PageChrome(collapse: _collapse, child: page),
      );
    }
    return AmbientGround(
      child: PageChrome(
        collapse: _collapse,
        child: Builder(
          builder: (context) => WidthClass.of(context) != WidthClass.compact
              ? _withSidebar(page)
              : bar
              ? _withBar(page)
              : page,
        ),
      ),
    );
  }

  Widget get _reload =>
      AppIconButton(AppIcons.refresh, label: '重新加载预览', onPress: reload);

  /// Stand-in for the bottom navigation of the shell.
  Widget _withBar(Widget page) => Stack(
    children: [
      Builder(
        builder: (context) {
          final media = MediaQuery.of(context);
          return MediaQuery(
            data: media.copyWith(
              padding: media.padding + const EdgeInsets.only(bottom: 76),
            ),
            child: page,
          );
        },
      ),
      Positioned(
        left: 0,
        right: 0,
        bottom: 0,
        height: 112,
        child: IgnorePointer(
          child: Builder(
            builder: (context) => DecoratedBox(
              decoration: BoxDecoration(gradient: AppPalette.of(context).fade),
            ),
          ),
        ),
      ),
      ValueListenableBuilder(
        valueListenable: _collapse,
        builder: (context, collapse, child) => Positioned(
          left: 16,
          right: 16,
          bottom: 12 - 96 * collapse,
          height: 64,
          child: child!,
        ),
        child: ToastDock(
          gap: AppSpace.s16,
          child: Builder(
            builder: (context) => GlassSurface(
              radius: AppRadius.xl,
              border: AppPalette.of(context).edge,
              raised: true,
              child: const Center(child: Text('导航', style: AppType.caption)),
            ),
          ),
        ),
      ),
    ],
  );

  Widget _withSidebar(Widget page) => Row(
    children: [
      Builder(
        builder: (context) => Container(
          key: const ValueKey('nav'),
          width: WidthClass.of(context) >= WidthClass.expanded ? 200 : 72,
          decoration: BoxDecoration(
            color: AppPalette.of(context).surfaceFill,
            border: Border(
              right: BorderSide(color: AppPalette.of(context).line),
            ),
          ),
        ),
      ),
      Expanded(child: page),
    ],
  );
}

/// Buttons in the body of a card: 4 lower, as the actions of a card are.
class _CardBar extends StatelessWidget {
  const _CardBar({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: AppSpace.s4),
    child: ActionBar(children: children),
  );
}

/// The size of the real keyboard matters here, not its look.
class _Keys extends StatelessWidget {
  const _Keys();

  @override
  Widget build(BuildContext context) => Container(
    width: 390,
    height: 268,
    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(12),
      gradient: const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0xFFDDE6F7), Color(0xFFCBD6EC)],
      ),
    ),
    child: Column(
      spacing: 8,
      children: [
        for (final row in const ['qwertyuiop', 'asdfghjkl', 'zxcvbnm', '，　。'])
          Expanded(
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              spacing: 6,
              children: [
                for (final key in row.split(''))
                  Flexible(
                    child: Container(
                      width: 34,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: const Color(0xFFFBFCFF),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        key,
                        style: const TextStyle(
                          fontSize: 20,
                          color: Color(0xFF131826),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
      ],
    ),
  );
}

class _Panel extends StatelessWidget {
  const _Panel({
    required this.count,
    required this.size,
    required this.vertical,
  });
  final int count;
  final double size;
  final bool vertical;

  static const _words = ['键道', '见到', '间道', '建道', '剑道', '渐到', '检到', '尖刀', '舰岛'];

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(4),
    decoration: BoxDecoration(
      color: const Color(0xFF1B2440),
      borderRadius: BorderRadius.circular(12),
    ),
    child: Flex(
      direction: vertical ? Axis.vertical : Axis.horizontal,
      mainAxisSize: MainAxisSize.min,
      spacing: 4,
      children: [
        for (final (index, word) in _words.take(count).indexed)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: index == 0 ? const Color(0xFF31508F) : null,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              '${index + 1} $word',
              style: TextStyle(
                fontSize: size,
                height: 1.4,
                color: const Color(0xFFEEF2FC),
              ),
            ),
          ),
      ],
    ),
  );
}

/// Runs [work] without waiting for its dialog.
void start(Future<void> work) => unawaited(work);
