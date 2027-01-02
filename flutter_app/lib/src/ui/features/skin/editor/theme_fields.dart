import '../../../../app/strings.dart';

/// How the editor shows a setting.
enum FieldKind {
  color,

  /// The alpha of a colour as a slider of its own.
  opacity,
  number,
  choice,
  toggle,
  text,
  font,
  weight,

  // As wide as the card.
  image,
  gradient,
  padding,
  tempo,
}

/// One setting of a theme. [path] is its place in the theme source.
class ThemeField {
  const ThemeField(this.kind, this.label, this.path, {this.onlyWith})
    : min = 0,
      max = 1,
      step = 1,
      unit = '',
      fallback = 0,
      zeroIsOff = false,
      options = const {};

  const ThemeField.color(String label, String path, {String? onlyWith})
    : this(FieldKind.color, label, path, onlyWith: onlyWith);

  const ThemeField.toggle(String label, String path)
    : this(FieldKind.toggle, label, path);

  const ThemeField.number(
    this.label,
    this.path,
    this.min,
    this.max, {
    this.step = 1,
    this.unit = '',
    this.fallback = 0,
    this.zeroIsOff = false,
    this.onlyWith,
  }) : kind = FieldKind.number,
       options = const {};

  const ThemeField.choice(this.label, this.path, this.options)
    : kind = FieldKind.choice,
      min = 0,
      max = 1,
      step = 1,
      unit = '',
      fallback = 0,
      zeroIsOff = false,
      onlyWith = null;

  final FieldKind kind;
  final String label;
  final String path;

  /// As shown: a field with the unit % is stored as a factor.
  final double min, max, step;
  final String unit;

  /// What a theme without the value uses.
  final double fallback;
  final bool zeroIsOff;
  final Map<String, String> options;

  /// Shown only while this other field is set.
  final String? onlyWith;

  /// Every place in the theme that the field writes to.
  List<String> get paths => switch (kind) {
    FieldKind.gradient => [
      '$path.backgroundGradient',
      '$path.backgroundGradientAngle',
    ],
    FieldKind.padding => [for (final side in paddingSides) '$path.$side'],
    FieldKind.tempo => tempoPaths,
    _ => [path],
  };

  /// The place that stands for the field in the preview.
  String get at => paths.first;
}

/// What a category offers next to its title. It changes the preview only.
enum PreviewTool { demo, paging }

class ThemeCategory {
  const ThemeCategory(this.label, this.fields, {this.tool});
  final String label;
  final List<ThemeField> fields;
  final PreviewTool? tool;
}

const paddingSides = [
  'paddingTop',
  'paddingBottom',
  'paddingLeft',
  'paddingRight',
];

const tempoPaths = [
  'mobile.keyboard.key.pressDuration',
  'mobile.keyboard.motion.keyPressDuration',
  'mobile.keyboard.motion.panelTransitionDuration',
  'mobile.keyboard.motion.tabSwitchDuration',
  'mobile.keyboard.motion.popupEnterDuration',
];

/// 节奏预设: one duration for each of [tempoPaths].
const tempos = {
  '关闭': [0.0, 0.0, 0.0, 0.0, 0.0],
  '利落': [60.0, 65.0, 140.0, 115.0, 90.0],
  '默认': [80.0, 95.0, 220.0, 180.0, 140.0],
  '舒缓': [150.0, 130.0, 300.0, 240.0, 190.0],
};

/// What a pressed key shows.
bool isPressEffect(String path) =>
    path.startsWith('mobile.keyboard.key.press') ||
    path.startsWith('mobile.keyboard.motion.');

List<ThemeField> _colors(String at, Map<String, String> fields) => [
  for (final MapEntry(key: name, value: label) in fields.entries)
    ThemeField.color(label, '$at.$name'),
];

const _keyTypes = {
  'keyTypes.function': '功能键',
  'keyTypes.space': '空格',
  'keyTypes.enter': '回车',
  'keyClasses.accent': '强调键',
};
const _commentPositions = {'inline': '词条旁', 'below': '词条下'};
const _candidateColors = {
  'borderColor': '候选边框',
  'selectedBackground': '高亮底色',
  'selectedBorderColor': '高亮边框',
  'foreground': '候选字色',
  'selectedForeground': '高亮字色',
  'labelColor': '序号字色',
  'selectedLabelColor': '高亮序号',
  'commentColor': '注释字色',
  'selectedCommentColor': '高亮注释',
};
const _common = [
  ThemeField.color('强调色', 'common.accentColor'),
  ThemeField.color('背景色', 'common.backgroundColor'),
  ThemeField.number('圆角', 'common.cornerRadius', 0, 28),
];
const _font = [
  ThemeField(FieldKind.font, '字体族', 'common.font.family'),
  ThemeField(FieldKind.weight, '字重', 'common.font.weight'),
];

const _key = 'mobile.keyboard.key', _bar = 'mobile.candidateBar';
const toolbarPath = 'mobile.keyboard.toolbar';
const _texture = 'mobile.keyboard.backgroundTexture';

final mobileThemeCategories = [
  const ThemeCategory('背景与纹理', [
    ThemeField(FieldKind.image, '背景图', 'mobile.keyboard.backgroundImage'),
    ThemeField.number(
      '背景不透明度',
      'mobile.keyboard.backgroundOpacity',
      0,
      100,
      unit: '%',
    ),
    ThemeField.color('键盘背景', 'mobile.keyboard.background'),
    ThemeField(FieldKind.gradient, '键盘渐变', 'mobile.keyboard'),
    ThemeField.choice('键盘纹理', _texture, {
      'none': '无',
      'grain': '颗粒',
      'dots': '点阵',
      'grid': '方格',
      'scanlines': '横纹',
    }),
    ThemeField.color(
      '纹理颜色',
      'mobile.keyboard.backgroundTextureColor',
      onlyWith: _texture,
    ),
    ThemeField.number(
      '纹理缩放',
      'mobile.keyboard.backgroundTextureScale',
      50,
      200,
      step: 10,
      unit: '%',
      fallback: 1,
      onlyWith: _texture,
    ),
  ]),
  const ThemeCategory('全局与按键', [
    ..._common,
    ThemeField.color('按键底色', '$_key.background'),
    ThemeField.color('按键字色', '$_key.foreground'),
    ThemeField.color('提示字色', '$_key.hintForeground'),
    ThemeField.number('按键圆角', '$_key.cornerRadius', 0, 24),
    ThemeField.number('按键字号', '$_key.fontScale', 80, 130, unit: '%'),
  ]),
  const ThemeCategory('字体', _font),
  ThemeCategory('功能键', [
    for (final MapEntry(:key, :value) in _keyTypes.entries) ...[
      ThemeField.color('$value底色', 'mobile.keyboard.$key.background'),
      ThemeField.color('$value边框', 'mobile.keyboard.$key.borderColor'),
      ThemeField.color('$value字色', 'mobile.keyboard.$key.foreground'),
    ],
    ..._colors('mobile.keyboard', const {
      'keyTypes.backspace.background': '退格键底色',
      'keyTypes.shift.background': 'Shift 键底色',
      'keyStates.shiftOn.background': 'Shift 开启底色',
    }),
    for (final MapEntry(:key, :value) in _keyTypes.entries)
      ThemeField.number(
        '$value边框宽度',
        'mobile.keyboard.$key.borderWidth',
        0,
        2,
        step: .5,
      ),
  ]),
  const ThemeCategory('按键细节', [
    ThemeField.color('边框', '$_key.borderColor'),
    ThemeField.color('按下底色', '$_key.pressedBackground'),
    ThemeField.color('选中底色', 'mobile.keyboard.keyStates.selected.background'),
    ThemeField.color('阴影', '$_key.shadowColor'),
    ThemeField.color('按下阴影', '$_key.pressedShadowColor'),
    ThemeField.color('高光', '$_key.highlightColor'),
    ThemeField(FieldKind.gradient, '按键渐变', _key),
    ThemeField.number('边框宽度', '$_key.borderWidth', 0, 2, step: .5),
    ThemeField.number('阴影偏移', '$_key.shadowOffsetY', 0, 4, step: .5),
    ThemeField.number('阴影横移', '$_key.shadowOffsetX', -4, 4, step: .5),
    ThemeField.number('阴影模糊', '$_key.shadowBlur', 0, 8, step: .5),
    ThemeField.number('高光横移', '$_key.highlightOffsetX', -4, 4, step: .5),
    ThemeField.number('高光纵移', '$_key.highlightOffsetY', -4, 4, step: .5),
    ThemeField.number('高光模糊', '$_key.highlightBlur', 0, 8, step: .5),
    ThemeField.number('提示字号', '$_key.hintFontScale', 80, 130, unit: '%'),
  ]),
  const ThemeCategory('动效与特效', [
    ThemeField(FieldKind.tempo, '节奏预设', 'mobile.keyboard.motion'),
    ThemeField.choice('键帽特效', '$_key.pressEffect', {
      'sink': '下沉',
      'none': '无',
      'scale': '缩放',
      'bounce': '回弹',
      'jelly': '果冻',
      'lift': '上浮',
      'glow': '光晕',
      'flash': '闪光',
      'ripple': '涟漪',
      'outline': '描边',
      'labelPop': '字符弹出',
      'colorCycle': '变色',
      'shine': '扫光',
      'swing': '摇摆',
    }),
    ThemeField.choice('叠加特效', '$_key.pressOverlay', {
      'none': '无',
      'ring': '光环',
      'sparkle': '火花',
      'confetti': '彩纸',
      'stars': '星星',
      'bubble': '气泡',
      'wave': '波纹',
      'ink': '墨迹',
      'charFly': '飞字',
      'firework': '烟花',
      'snow': '雪花',
      'petals': '花瓣',
      'hearts': '爱心',
      'coins': '铜钱',
      'lanterns': '灯笼',
      'bolt': '电光',
      'pixels': '像素',
    }),
    ThemeField.choice('邻键特效', '$_key.pressNeighbors', {
      'none': '无',
      'avoid': '避让',
      'shrink': '收缩',
      'domino': '多米诺',
      'shake': '晃动',
      'lightWave': '光浪',
      'rainbowWave': '彩虹浪',
    }),
    ThemeField.color('特效色', '$_key.pressEffectColor'),
    ThemeField.number(
      '特效时长',
      '$_key.pressDuration',
      0,
      200,
      step: 5,
      unit: ' ms',
      fallback: 80,
      zeroIsOff: true,
    ),
    ThemeField.number(
      '按键过渡',
      'mobile.keyboard.motion.keyPressDuration',
      0,
      250,
      step: 5,
      unit: ' ms',
      fallback: 95,
      zeroIsOff: true,
    ),
    ThemeField.number(
      '面板切换',
      'mobile.keyboard.motion.panelTransitionDuration',
      0,
      500,
      step: 10,
      unit: ' ms',
      fallback: 220,
      zeroIsOff: true,
    ),
    ThemeField.number(
      '标签切换',
      'mobile.keyboard.motion.tabSwitchDuration',
      0,
      400,
      step: 10,
      unit: ' ms',
      fallback: 180,
      zeroIsOff: true,
    ),
    ThemeField.number(
      '弹窗入场',
      'mobile.keyboard.motion.popupEnterDuration',
      0,
      350,
      step: 10,
      unit: ' ms',
      fallback: 140,
      zeroIsOff: true,
    ),
  ], tool: PreviewTool.demo),
  ThemeCategory('候选栏', [
    const ThemeField.choice('注释位置', '$_bar.commentPosition', _commentPositions),
    const ThemeField.number('注释字号', '$_bar.commentFontSize', 9, 24),
    ..._colors(_bar, const {
      'itemBackground': '候选底色',
      ..._candidateColors,
      'background': '栏背景',
      'expandedBackground': '展开背景',
    }),
    const ThemeField.number('边框宽度', '$_bar.borderWidth', 0, 2, step: .5),
    const ThemeField.number(
      '高亮边框宽度',
      '$_bar.selectedBorderWidth',
      0,
      3,
      step: .5,
    ),
    const ThemeField.number('圆角', '$_bar.cornerRadius', 0, 24),
    const ThemeField.number('横向内边距', '$_bar.paddingX', 0, 28),
    const ThemeField.number('文字间距', '$_bar.inlineGap', 0, 18),
    const ThemeField.number('字号缩放', '$_bar.fontScale', 80, 130, unit: '%'),
    const ThemeField.toggle('显示注释', '$_bar.showComment'),
  ]),
  ThemeCategory('工具栏', [
    ..._colors(toolbarPath, const {
      'background': '栏背景',
      'foreground': '图标字色',
      'buttonBackground': '按钮底色',
      'buttonBorderColor': '按钮边框',
      'activeBackground': '强调底色',
      'activeBorderColor': '强调边框',
      'selectedBackground': '选中底色',
      'selectedForeground': '选中字色',
      'pressedBackground': '按下底色',
    }),
    const ThemeField.number(
      '边框宽度',
      '$toolbarPath.buttonBorderWidth',
      0,
      2,
      step: .5,
    ),
    const ThemeField.number('按钮圆角', '$toolbarPath.buttonCornerRadius', 0, 24),
  ]),
];

final pcThemeCategories = [
  const ThemeCategory('背景与材质', [
    ThemeField.choice('背景材质', 'pc.panel.material', {
      'flat': '普通',
      'frosted': '磨砂玻璃',
      'liquid': '液态玻璃',
    }),
    ThemeField(FieldKind.image, '背景图', 'pc.panel.backgroundImage'),
    ThemeField.color('面板背景', 'pc.panel.background'),
    ThemeField(FieldKind.opacity, '背景不透明度', 'pc.panel.background'),
  ]),
  const ThemeCategory('全局与布局', [
    ..._common,
    ThemeField.choice('方向', 'pc.panel.orientation', {
      'horizontal': '横排',
      'vertical': '竖排',
    }),
  ]),
  const ThemeCategory('字体', [
    ..._font,
    ThemeField.number(AppStrings.candidateFontSize, 'pc.font.size', 10, 36),
    ThemeField.number('序号字号', 'pc.font.labelSize', 9, 28),
    ThemeField.number('编码字号', 'pc.font.preeditSize', 9, 28),
  ]),
  const ThemeCategory('面板', [
    ThemeField.color('面板边框', 'pc.panel.borderColor'),
    ThemeField.number('边框宽度', 'pc.panel.borderWidth', 0, 4, step: .5),
    ThemeField.number('面板圆角', 'pc.panel.cornerRadius', 0, 28),
    ThemeField(FieldKind.padding, '面板内边距', 'pc.panel'),
    ThemeField.number('候选间距', 'pc.panel.gap', 0, 24),
    ThemeField.number('编码间距', 'pc.panel.preeditGap', 0, 48),
    ThemeField.toggle('面板阴影', 'pc.panel.shadow'),
  ]),
  ThemeCategory('候选', [
    const ThemeField.choice(
      '注释位置',
      'pc.candidate.commentPosition',
      _commentPositions,
    ),
    const ThemeField.number('注释字号', 'pc.font.commentSize', 9, 28),
    ..._colors('pc.candidate', const {
      'background': '候选底色',
      ..._candidateColors,
      'hoverBackground': '悬停底色',
      'separatorColor': '分隔线颜色',
    }),
    const ThemeField.number('边框宽度', 'pc.candidate.borderWidth', 0, 3, step: .5),
    const ThemeField.number('高亮圆角', 'pc.candidate.cornerRadius', 0, 24),
    const ThemeField.number('候选左右内间距', 'pc.candidate.paddingX', 0, 28),
    const ThemeField.number('候选上下内间距', 'pc.candidate.paddingY', 0, 24),
    const ThemeField.toggle('竖排高亮等宽', 'pc.candidate.verticalFullWidth'),
    const ThemeField.toggle('显示候选分隔线', 'pc.candidate.separatorVisible'),
    const ThemeField(FieldKind.text, '序号后缀', 'pc.candidate.labelSuffix'),
  ]),
  const ThemeCategory('翻页按钮', [
    ThemeField.toggle('横排（非内嵌）隐藏', 'pc.navigation.hideHorizontal'),
    ThemeField.toggle('横排（内嵌）隐藏', 'pc.navigation.hideHorizontalEmbedded'),
    ThemeField.toggle('竖排（非内嵌）隐藏', 'pc.navigation.hideVertical'),
    ThemeField.toggle('竖排（内嵌）隐藏', 'pc.navigation.hideVerticalEmbedded'),
  ], tool: PreviewTool.paging),
  const ThemeCategory('模式提示', [
    ThemeField.color('背景', 'pc.modeHint.background'),
    ThemeField.color('边框', 'pc.modeHint.borderColor'),
    ThemeField.color('字色', 'pc.modeHint.foreground'),
    ThemeField.color('文字描边颜色', 'pc.modeHint.textOutlineColor'),
    ThemeField.number('边框宽度', 'pc.modeHint.borderWidth', 0, 4, step: .5),
    ThemeField.number('字号', 'pc.modeHint.fontSize', 10, 42),
    ThemeField.number('宽度', 'pc.modeHint.width', 28, 180),
    ThemeField.number('高度', 'pc.modeHint.height', 22, 140),
    ThemeField.number('圆角', 'pc.modeHint.cornerRadius', 0, 32),
    ThemeField.toggle('阴影', 'pc.modeHint.shadow'),
  ]),
];

List<ThemeCategory> themeCategories({required bool mobile}) =>
    mobile ? mobileThemeCategories : pcThemeCategories;

/// Settings of the same part of the preview.
String previewPart(String path) {
  if (isPressEffect(path)) return 'mobile.keyboard.key.press';
  if (path.startsWith('mobile.keyboard.key.') ||
      path.startsWith('mobile.keyboard.keyStates.selected.')) {
    return 'mobile.keyboard.key';
  }
  for (final part in const [
    'mobile.keyboard.keyTypes.space.',
    'mobile.keyboard.keyTypes.enter.',
    'mobile.keyboard.keyTypes.backspace.',
    'mobile.keyboard.keyTypes.shift.',
    'mobile.keyboard.keyTypes.function.',
    'mobile.keyboard.keyClasses.accent.',
    'mobile.keyboard.keyStates.shiftOn.',
    'mobile.keyboard.toolbar.',
    'mobile.candidateBar.',
  ]) {
    if (path.startsWith(part)) return part;
  }
  return path;
}
