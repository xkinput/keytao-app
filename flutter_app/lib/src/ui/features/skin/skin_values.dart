import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/types.dart';

/// A setting that the previews show before it is saved.
enum SkinValue {
  accent,
  background,
  radius,
  fontWeight,
  fontSize,
  maxWidth,
  orientation,
  colorScheme,
}

/// The saved look of the input method and, while a slider or a colour is
/// dragged or saving, the value under the finger.
class SkinValues extends ChangeNotifier {
  SkinValues(this.controller)
    : _source = controller.uiSettings,
      _adjustments = controller.themeAdjustments,
      _skinRevision = controller.skinRevision,
      _activeThemeId = controller.activeThemeId {
    controller.addListener(_changed);
  }
  final AppController controller;
  ImeUiSettingsDto? _source;
  ThemeAdjustmentsDto _adjustments;
  int _skinRevision;
  String? _activeThemeId;
  final _pending = <SkinValue, Object?>{};
  final _generation = <SkinValue, int>{};
  final _saving = <SkinValue>{};
  (SkinValue, Object?)? _queued;
  Timer? _timer;
  bool _disposed = false;

  ImeUiSettingsDto? get _saved => controller.uiSettings;
  ThemeAdjustmentsDto get _record => controller.themeAdjustments;

  static String? _emptyToNull(String? value) =>
      value == null || value.isEmpty ? null : value;

  T _value<T>(SkinValue value, T saved) =>
      _pending.containsKey(value) ? _pending[value] as T : saved;

  String? get accentOverride => _pending.containsKey(SkinValue.accent)
      ? _emptyToNull(_pending[SkinValue.accent] as String?)
      : _emptyToNull(_record.accentColor);

  bool get hasAccentOverride => accentOverride != null;

  String get accent =>
      accentOverride ?? _saved?.accentColor ?? themeAccents.keys.first;

  String? get backgroundOverride => _pending.containsKey(SkinValue.background)
      ? _emptyToNull(_pending[SkinValue.background] as String?)
      : _emptyToNull(_record.backgroundColor);

  bool get hasBackgroundOverride => backgroundOverride != null;

  String get background => backgroundOverride ?? '';

  /// Null means the radius of the theme.
  double? get radius => _value(SkinValue.radius, _record.cornerRadius);

  bool get hasRadiusOverride => radius != null;

  /// Effective weight override from pending write or saved adjustment record.
  String? get fontWeightOverride => _pending.containsKey(SkinValue.fontWeight)
      ? _emptyToNull(_pending[SkinValue.fontWeight] as String?)
      : _emptyToNull(_record.fontWeight);

  bool get hasFontWeightOverride => fontWeightOverride != null;

  /// Pending weight while saving; null means use the theme's saved weight.
  String? get fontWeight => _pending[SkinValue.fontWeight] as String?;

  double? get fontSizeOverride => _value(SkinValue.fontSize, _record.fontSize);

  bool get hasFontSizeOverride => fontSizeOverride != null;

  double get fontSize => fontSizeOverride ?? _saved?.fontSize ?? 18;

  /// Null means the default width.
  double? get maxWidth =>
      _value(SkinValue.maxWidth, _saved?.candidatePanelMaxWidth);

  PanelOrientationDto? get _savedRecordOrientation =>
      switch (_record.orientation) {
        final String name =>
          PanelOrientationDto.values
              .where((value) => value.name == name)
              .firstOrNull,
        null => null,
      };

  PanelOrientationDto get orientation => _value(
    SkinValue.orientation,
    _savedRecordOrientation ??
        _saved?.orientation ??
        PanelOrientationDto.horizontal,
  );

  UiColorSchemeDto get colorScheme => _value(
    SkinValue.colorScheme,
    _saved?.colorScheme ?? UiColorSchemeDto.auto,
  );

  void _changed() {
    if (identical(_source, controller.uiSettings) &&
        _adjustments == controller.themeAdjustments &&
        _skinRevision == controller.skinRevision &&
        _activeThemeId == controller.activeThemeId) {
      return;
    }
    final themeChanged = _activeThemeId != controller.activeThemeId;
    _source = controller.uiSettings;
    _adjustments = controller.themeAdjustments;
    _skinRevision = controller.skinRevision;
    _activeThemeId = controller.activeThemeId;
    if (_disposed) return;
    if (themeChanged) {
      _stop();
      _pending.removeWhere((key, _) => !_saving.contains(key));
    }
    notifyListeners();
  }

  /// Shows [next] in the previews only, at most every 80 ms.
  void show(SkinValue value, Object? next) {
    _generation[value] = (_generation[value] ?? 0) + 1;
    _queued = (value, next);
    _timer ??= Timer(const Duration(milliseconds: 80), () {
      _timer = null;
      final (value, next) = _queued!;
      _pending[value] = next;
      notifyListeners();
    });
  }

  void _stop() {
    _timer?.cancel();
    _timer = null;
    _queued = null;
  }

  /// Ends [show] without saving.
  void revert(SkinValue value) {
    if (_queued?.$1 == value) _stop();
    if (!_saving.contains(value) && _pending.containsKey(value)) {
      _pending.remove(value);
      notifyListeners();
    }
  }

  /// Shows [next] at once and takes it back when it cannot be saved. Null is
  /// the default of the theme.
  Future<void> save(SkinValue value, Object? next) async {
    if (_queued?.$1 == value) _stop();
    final gen = (_generation[value] ?? 0) + 1;
    _generation[value] = gen;
    _saving.add(value);
    _pending[value] = next;
    notifyListeners();
    final c = controller;
    final saved = await switch (value) {
      SkinValue.accent => c.setThemeAdjustment(
        'accentColor',
        next is String && next.isEmpty ? null : next,
      ),
      SkinValue.background => c.setThemeAdjustment(
        'backgroundColor',
        next is String && next.isEmpty ? null : next,
      ),
      SkinValue.radius => c.setThemeAdjustment('cornerRadius', next),
      SkinValue.fontWeight => c.setThemeAdjustment('fontWeight', next),
      SkinValue.fontSize => c.setThemeAdjustment('fontSize', next),
      SkinValue.maxWidth => c.saveCandidatePanelMaxWidth(next as double?),
      SkinValue.orientation => c.setThemeAdjustment(
        'orientation',
        (next as PanelOrientationDto?)?.name,
        hideCandidatePanel: next != null ? false : null,
      ),
      SkinValue.colorScheme => c.saveUi(colorScheme: next! as UiColorSchemeDto),
    };
    if (_disposed) return;
    if (_generation[value] == gen) {
      _saving.remove(value);
      _pending.remove(value);
      if (!saved) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _stop();
    controller.removeListener(_changed);
    super.dispose();
  }
}
