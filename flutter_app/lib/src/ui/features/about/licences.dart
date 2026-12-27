import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart' show errorText;
import '../../../app/options.dart';
import '../../components/components.dart';

/// Text with a heading for a part that has its own licence.
typedef LicencePart = ({String? heading, String text});

Future<LicencePart> _read(List<String> files, [String? heading]) async => (
  heading: heading,
  text: (await Future.wait([
    for (final file in files)
      rootBundle
          .loadString('assets/licenses/$file.txt')
          .then(
            // The other files hold a fact per line.
            (text) =>
                file.endsWith('LICENSE') ? reflowLicence(text) : text.trim(),
          ),
  ])).join('\n\n'),
);

/// [text] without the line breaks inside its paragraphs, which are meant for a
/// terminal. A list item and the line after a short one (a name, a title) keep
/// their own line; a centred title moves to the edge.
@visibleForTesting
String reflowLicence(String text) => [
  for (final block
      in text
          .replaceAll('\r', '')
          .trimRight()
          .split(RegExp(r'\n(?:[ \t]*\n)+')))
    _reflow(block),
].join('\n\n').trimLeft();

String _reflow(String block) {
  final out = StringBuffer();
  var last = '';
  for (final line in block.split('\n')) {
    final text = line.trim();
    if (last.length < 45 || text.startsWith(RegExp('[-*] '))) {
      final indent = line.length - line.trimLeft().length;
      out
        ..write(last.isEmpty ? '' : '\n')
        ..write(' ' * (indent > 10 ? 0 : indent));
    } else {
      out.write(' ');
    }
    out.write(text);
    last = text;
  }
  return out.toString();
}

/// Name, licence and text of what KeyTao ships beside Dart packages.
final List<(String, String, Future<List<LicencePart>> Function())>
bundledLicences = [
  (
    'Tabler Icons',
    'MIT',
    () => Future.wait([
      _read(['tabler-icons-LICENSE']),
    ]),
  ),
  // With the parts that are linked into it.
  (
    'librime',
    'BSD-3-Clause',
    () => Future.wait([
      _read(['librime-LICENSE']),
      _read([
        'chinese-ime-lm-NOTICE',
        'chinese-ime-lm-LICENSE',
      ], 'chinese-ime-lm · Apache-2.0'),
      _read(['librime-lua-LICENSE'], 'librime-lua · BSD-3-Clause'),
      _read(['lua-LICENSE'], 'Lua · MIT'),
      _read([
        'librime-octagram-SOURCE',
        'librime-octagram-LICENSE',
      ], 'librime-octagram · BSD-3-Clause'),
      _read(['librime-predict-LICENSE'], 'librime-predict · BSD-3-Clause'),
      _read(['leveldb-LICENSE'], 'leveldb · BSD-3-Clause'),
      _read([
        'marisa-trie-LICENSE',
      ], 'marisa-trie · BSD-2-Clause OR LGPL-2.1-or-later'),
      _read(['yaml-cpp-LICENSE'], 'yaml-cpp · MIT'),
      _read(['spdlog-LICENSE'], 'spdlog · MIT'),
      _read(['fmt-LICENSE'], 'fmt · MIT'),
    ]),
  ),
  (
    'libjd-engine',
    'GPL-3.0',
    () => Future.wait([
      _read(['libjd-engine-SOURCE', 'libjd-engine-LICENSE']),
    ]),
  ),
  (
    'Flutter',
    'BSD-3-Clause',
    () => Future.wait([
      _read(['flutter-LICENSE']),
    ]),
  ),
  (
    'OpenCC',
    'Apache-2.0',
    () => Future.wait([
      _read(['opencc-LICENSE']),
    ]),
  ),
];

Future<void> showLicence(
  BuildContext context,
  String name,
  Future<List<LicencePart>> parts,
) => showAppDialog<void>(
  context,
  large: true,
  builder: (context) => DialogPane(
    title: name,
    actions: [
      AppButton(AppStrings.close, onPress: () => Navigator.pop(context)),
    ],
    child: FutureBuilder(
      future: parts,
      builder: (_, snapshot) => switch (snapshot) {
        AsyncSnapshot(:final error?) => _failed(error),
        AsyncSnapshot(:final data?) => _LicenceText(data),
        _ => const Skeleton(lines: 6),
      },
    ),
  ),
);

Widget _failed(Object error) => NoticeBanner(
  tone: Tone.error,
  title: '读取许可失败',
  description: errorText(error),
);

class _LicenceText extends StatelessWidget {
  const _LicenceText(this.parts);
  final List<LicencePart> parts;

  @override
  Widget build(BuildContext context) => SelectionArea(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s8,
      children: [
        for (final part in parts) ...[
          if (part.heading case final heading?)
            Text(heading, style: AppType.strong),
          Text(
            part.text.trim(),
            style: AppType.caption.copyWith(
              color: AppPalette.of(context).muted,
            ),
          ),
        ],
      ],
    ),
  );
}

/// The licences of all packages in the App, as Flutter collects them.
class LicencesPage extends StatefulWidget {
  const LicencesPage({super.key});

  @override
  State<LicencesPage> createState() => _LicencesPageState();
}

class _LicencesPageState extends State<LicencesPage> {
  late final Future<Map<String, List<LicenseEntry>>> _packages = _collect();
  String? _chosen;

  static Future<Map<String, List<LicenseEntry>>> _collect() async {
    final packages = <String, List<LicenseEntry>>{};
    await for (final entry in LicenseRegistry.licenses) {
      for (final name in entry.packages) {
        (packages[name] ??= []).add(entry);
      }
    }
    return {
      for (final name
          in packages.keys.toList()
            ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase())))
        name: packages[name]!,
    };
  }

  static List<String> _paragraphs(List<LicenseEntry> entries) => [
    for (final (index, entry) in entries.indexed) ...[
      if (index > 0) '———',
      for (final part in entry.paragraphs)
        '${'  ' * math.max(0, part.indent)}${part.text}',
    ],
  ];

  @override
  Widget build(BuildContext context) {
    final columns = WidthClass.of(context) >= WidthClass.expanded;
    return FutureBuilder(
      future: _packages,
      builder: (context, snapshot) => PageScaffold(
        title: '全部开源许可',
        onBack: () => Navigator.pop(context),
        form: !columns,
        children: [
          switch (snapshot) {
            AsyncSnapshot(:final error?) => _failed(error),
            AsyncSnapshot(data: null) => const AppCard(
              children: [Skeleton(lines: 6)],
            ),
            AsyncSnapshot(data: final packages?)
                when columns && packages.isNotEmpty =>
              _columns(context, packages),
            AsyncSnapshot(data: final packages?) => SettingGroup(
              children: [
                for (final MapEntry(key: name, value: entries)
                    in packages.entries)
                  SettingTile.action(
                    label: name,
                    onPress: () => showLicence(
                      context,
                      name,
                      SynchronousFuture([
                        (
                          heading: null,
                          text: _paragraphs(entries).join('\n\n'),
                        ),
                      ]),
                    ),
                  ),
              ],
            ),
          },
        ],
      ),
    );
  }

  /// List and text side by side, each with its own scrolling: the text of a
  /// name far down the list must not start above the window.
  Widget _columns(
    BuildContext context,
    Map<String, List<LicenseEntry>> packages,
  ) {
    final chosen = _chosen ?? packages.keys.first;
    final paragraphs = _paragraphs(packages[chosen]!);
    final height = math.max(
      320.0,
      MediaQuery.sizeOf(context).height - 72 - 8 - 48,
    );
    final line = Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpace.s16),
      child: SizedBox(
        height: 1,
        child: ColoredBox(color: AppPalette.of(context).line),
      ),
    );
    return PageColumns(
      flex: const [4, 8],
      children: [
        _Sheet(
          height: height,
          child: ListView.separated(
            primary: false,
            itemCount: packages.length,
            separatorBuilder: (_, _) => line,
            itemBuilder: (context, index) {
              final name = packages.keys.elementAt(index);
              return _PackageLine(
                name,
                chosen: name == chosen,
                onPress: () => setState(() => _chosen = name),
              );
            },
          ),
        ),
        _Sheet(
          height: height,
          child: SelectionArea(
            child: ListView.separated(
              key: ValueKey(chosen),
              primary: false,
              padding: const EdgeInsets.all(AppSpace.s16),
              itemCount: paragraphs.length + 1,
              separatorBuilder: (_, _) => const SizedBox(height: AppSpace.s16),
              itemBuilder: (context, index) => index == 0
                  ? Text(chosen, style: AppType.title)
                  : Text(
                      paragraphs[index - 1],
                      style: AppType.caption.copyWith(
                        color: AppPalette.of(context).muted,
                      ),
                    ),
            ),
          ),
        ),
      ],
    );
  }
}

/// A card that scrolls inside.
class _Sheet extends StatelessWidget {
  const _Sheet({required this.height, required this.child});
  final double height;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      height: height,
      decoration: AppDecoration(
        color: palette.surfaceFill,
        border: palette.line,
        highlight: palette.highlight,
        radius: AppRadius.lg,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(
          AppRadius.lg - AppDecoration.borderWidth,
        ),
        child: child,
      ),
    );
  }
}

class _PackageLine extends StatelessWidget {
  const _PackageLine(this.name, {required this.chosen, required this.onPress});
  final String name;
  final bool chosen;
  final VoidCallback onPress;

  @override
  Widget build(BuildContext context) => Pressable(
    label: name,
    selected: chosen,
    ringInside: true,
    bounce: false,
    onPress: onPress,
    builder: (context, state) {
      final palette = AppPalette.of(context);
      final density = AppDensity.of(context);
      return Container(
        height: density.row,
        padding: const EdgeInsets.symmetric(horizontal: AppSpace.s16),
        alignment: AlignmentDirectional.centerStart,
        decoration: AppDecoration(
          color: chosen || state == PressState.idle ? null : palette.hover,
          gradient: chosen ? palette.softFill : null,
        ),
        child: Text(
          name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: density.labelStyle.copyWith(
            color: chosen ? palette.onAccentSoft : palette.ink,
            fontWeight: chosen ? FontWeight.w600 : null,
          ),
        ),
      );
    },
  );
}
