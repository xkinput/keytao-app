import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart' show errorText;
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../skin/pinned_columns.dart';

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

/// The name of the licence with this [text], null for a text of its own.
@visibleForTesting
String? licenceKind(String text) {
  final words = text.replaceAll(RegExp(r'\s+'), ' ');
  bool has(String part) => words.contains(part);
  if (has('Apache License')) return 'Apache-2.0';
  if (has('Mozilla Public License')) return 'MPL-2.0';
  if (has('Permission is hereby granted, free of charge')) return 'MIT';
  if (has('Permission to use, copy, modify, and/or distribute')) return 'ISC';
  if (has('Redistribution and use in source and binary forms')) {
    return has('Neither the name') || has('may not be used to endorse')
        ? 'BSD-3-Clause'
        : 'BSD-2-Clause';
  }
  return null;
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
  (
    'SenseVoice / ggml',
    'MIT',
    () => Future.wait([
      _read(['sensevoice-model-NOTICE'], 'SenseVoiceSmall Model'),
      _read(['sensevoice-LICENSE'], 'SenseVoice / FunASR · MIT'),
      _read(['ggml-LICENSE'], 'ggml · MIT'),
    ]),
  ),
  (
    'TinyASR',
    'GPL-3.0-or-later',
    () => Future.wait([
      _read(['tinyasr-LICENSE-EXCEPTION'], 'TinyASR · Store Exception'),
      _read(['tinyasr-LICENSE'], 'TinyASR · GPL-3.0-or-later'),
    ]),
  ),
  (
    'PP-OCRv6 / RTen',
    'Apache-2.0 · MIT',
    () => Future.wait([
      _read(['ppocrv6-NOTICE', 'ppocrv6-LICENSE'], 'PP-OCRv6 · Apache-2.0'),
      _read(['rten-LICENSE'], 'RTen · MIT OR Apache-2.0'),
    ]),
  ),
  (
    'Unicode CLDR',
    'Unicode-3.0',
    () => Future.wait([
      _read(['unicode-LICENSE'], 'Unicode CLDR · Unicode-3.0'),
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
      spacing: AppSpace.s16,
      children: [
        for (final part in parts)
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s8,
            children: [
              if (part.heading case final heading?)
                Text(heading, style: AppType.strong),
              Text(
                part.text.trim(),
                style: AppType.caption.copyWith(
                  color: AppPalette.of(context).muted,
                ),
              ),
            ],
          ),
      ],
    ),
  );
}

/// The licences of one package.
typedef _Package = ({String name, String? kind, List<String> paragraphs});

/// The licences of all packages in the App, as Flutter collects them.
class LicencesPage extends StatefulWidget {
  const LicencesPage({super.key});

  @override
  State<LicencesPage> createState() => _LicencesPageState();
}

class _LicencesPageState extends State<LicencesPage> {
  late final Future<List<_Package>> _packages = _collect();
  String? _chosen;

  static Future<List<_Package>> _collect() async {
    final packages = <String, List<List<String>>>{};
    await for (final entry in LicenseRegistry.licenses) {
      final paragraphs = [
        for (final part in entry.paragraphs)
          '${'  ' * math.max(0, part.indent)}${part.text}',
      ];
      for (final name in entry.packages) {
        (packages[name] ??= []).add(paragraphs);
      }
    }
    return [
      for (final name
          in packages.keys.toList()
            ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase())))
        (
          name: name,
          kind: switch ({
            for (final entry in packages[name]!) ?licenceKind(entry.join(' ')),
          }.join('、')) {
            '' => null,
            final kinds => kinds,
          },
          paragraphs: [
            for (final (index, entry) in packages[name]!.indexed) ...[
              if (index > 0) '———',
              ...entry,
            ],
          ],
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final columns = WidthClass.of(context) >= WidthClass.expanded;
    return FutureBuilder(
      future: _packages,
      builder: (context, snapshot) {
        final packages = snapshot.data ?? const [];
        final chosen =
            packages.where((package) => package.name == _chosen).firstOrNull ??
            packages.firstOrNull;
        final list = SettingGroup(
          children: [
            for (final package in packages)
              _PackageLine(
                package,
                chosen: columns ? package == chosen : null,
                onPress: () => columns
                    ? setState(() => _chosen = package.name)
                    : showLicence(
                        context,
                        package.name,
                        SynchronousFuture([
                          (
                            heading: null,
                            text: package.paragraphs.join('\n\n'),
                          ),
                        ]),
                      ),
              ),
          ],
        );
        return LayoutBuilder(
          builder: (context, box) {
            final width = WidthClass.of(context);
            final gap = width.gutter;
            final content = math.min(
              AppWidth.page,
              math.max(0.0, box.maxWidth - 2 * width.margin),
            );
            // Match the 12-column CSS grid (`PageColumns`): col-4 / col-8 span
            // their own internal gaps so col-4 is 296 px and col-8 is 616 px
            // at 1200 px instead of 304 / 608.
            final flex4 = math.max(
              1,
              (((content + gap) * 4 / 12 - gap) * 100).round(),
            );
            final flex8 = math.max(
              1,
              (((content + gap) * 8 / 12 - gap) * 100).round(),
            );
            return PageScaffold(
              title: '全部开源许可',
              onBack: () => Navigator.pop(context),
              form: !columns,
              sliver: columns && chosen != null
                  ? PinnedColumns(
                      columns: [
                        (flex: flex4, pinned: null, body: list),
                        (flex: flex8, pinned: _PackageCard(chosen), body: null),
                      ],
                    )
                  : null,
              children: [
                if (snapshot.error case final error?)
                  _failed(error)
                else if (!snapshot.hasData)
                  const AppCard(children: [Skeleton(lines: 6)])
                else if (!columns || chosen == null)
                  list,
              ],
            );
          },
        );
      },
    );
  }
}

/// The text beside the list. It stays in the window and scrolls inside where
/// it is longer.
class _PackageCard extends StatelessWidget {
  const _PackageCard(this.package);
  final _Package package;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final window = MediaQuery.sizeOf(context).height;
    return Container(
      // Below the header, with 8 above and below.
      constraints: BoxConstraints(maxHeight: math.max(320, window - 72 - 16)),
      padding: const EdgeInsets.all(AppSpace.s16),
      decoration: AppDecoration(
        color: palette.surfaceFill,
        border: palette.line,
        highlight: palette.highlight,
        radius: AppRadius.lg,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s12,
        children: [
          SectionHeader(
            title: package.name,
            description: package.kind,
            minHeight: 24,
          ),
          Flexible(
            child: SelectionArea(
              // A long text is built while it scrolls.
              child: ListView.builder(
                key: ValueKey(package.name),
                primary: false,
                shrinkWrap: true,
                itemCount: package.paragraphs.length,
                itemBuilder: (context, index) => Padding(
                  padding: EdgeInsets.only(top: index == 0 ? 0 : AppSpace.s16),
                  child: Text(
                    package.paragraphs[index],
                    style: AppType.caption.copyWith(color: palette.muted),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PackageLine extends StatelessWidget {
  const _PackageLine(
    this.package, {
    required this.chosen,
    required this.onPress,
  });
  final _Package package;

  /// Null where the text opens in a dialog.
  final bool? chosen;
  final VoidCallback onPress;

  @override
  Widget build(BuildContext context) => Pressable(
    label: [package.name, ?package.kind].join('，'),
    selected: chosen ?? false,
    ringInside: true,
    bounce: false,
    onPress: onPress,
    builder: (context, state) {
      final palette = AppPalette.of(context);
      final density = AppDensity.of(context);
      final chosen = this.chosen ?? false;
      return Container(
        height: density.row,
        padding: const EdgeInsets.symmetric(horizontal: AppSpace.s16),
        decoration: AppDecoration(
          color: chosen || state == PressState.idle ? null : palette.hover,
          gradient: chosen ? palette.softFill : null,
        ),
        child: Row(
          spacing: AppSpace.s12,
          children: [
            Expanded(
              child: Text(
                package.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: chosen
                    ? AppType.strong.copyWith(color: palette.onAccentSoft)
                    : AppType.body,
              ),
            ),
            if (this.chosen == null)
              Row(
                spacing: AppSpace.s8,
                children: [
                  if (package.kind case final kind?)
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 180),
                      child: Text(
                        kind,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: density.labelStyle.copyWith(
                          color: palette.mutedControl,
                        ),
                      ),
                    ),
                  Icon(
                    AppIcons.chevronRight,
                    size: AppIconSize.small,
                    color: palette.mutedControl,
                  ),
                ],
              ),
          ],
        ),
      );
    },
  );
}
