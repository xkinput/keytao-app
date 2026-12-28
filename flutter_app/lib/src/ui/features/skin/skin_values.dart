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
/// dragged, the value under the finger.
class SkinValues extends ChangeNotifier {
  SkinValues(this.controller)
    : _source = controller.uiSettings,
      _skinRevision = controller.skinRevision {
    controller.addListener(_changed);
  }
  final AppController controller;
  ImeUiSettingsDto? _source;
  int _skinRevision;
  final _pending = <SkinValue, Object?>{};
  (SkinValue, Object?)? _queued;
  Timer? _timer;
  bool _disposed = false;

  ImeUiSettingsDto? get _saved => controller.uiSettings;

  T _value<T>(SkinValue value, T saved) =>
      _pending.containsKey(value) ? _pending[value] as T : saved;

  String get accent {
    final pending = _pending[SkinValue.accent] as String?;
    if (_pending.containsKey(SkinValue.accent) &&
        pending != null &&
        pending.isNotEmpty) {
      return pending;
    }
    return _saved?.accentColor ?? themeAccents.keys.first;
  }
  String get background =>
      _value(SkinValue.background, _saved?.backgroundColor ?? '');

  /// Null means the radius of the theme.
  double? get radius => _value(SkinValue.radius, _saved?.cornerRadius);

  /// Pending weight while saving; null means use the theme's saved weight.
  String? get fontWeight => _pending[SkinValue.fontWeight] as String?;
  double get fontSize => _value(SkinValue.fontSize, _saved?.fontSize ?? 18);

  /// Null means the default width.
  double? get maxWidth =>
      _value(SkinValue.maxWidth, _saved?.candidatePanelMaxWidth);
  PanelOrientationDto get orientation => _value(
    SkinValue.orientation,
    _saved?.orientation ?? PanelOrientationDto.horizontal,
  );
  UiColorSchemeDto get colorScheme => _value(
    SkinValue.colorScheme,
    _saved?.colorScheme ?? UiColorSchemeDto.auto,
  );

  void _changed() {
    if (identical(_source, controller.uiSettings) &&
        _skinRevision == controller.skinRevision) {
      return;
    }
    _source = controller.uiSettings;
    _skinRevision = controller.skinRevision;
    _clear();
  }

  /// Back to what is saved.
  void _clear() {
    _stop();
    if (_pending.isEmpty || _disposed) return;
    _pending.clear();
    notifyListeners();
  }

  /// Shows [next] in the previews only, at most every 80 ms.
  void show(SkinValue value, Object? next) {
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
  }

  /// Ends [show] without saving.
  void revert(SkinValue value) {
    _stop();
    if (_pending.containsKey(value)) {
      _pending.remove(value);
      notifyListeners();
    }
  }

  /// Shows [next] at once and takes it back when it cannot be saved. Null is
  /// the default of the theme.
  Future<void> save(SkinValue value, Object? next) async {
    _stop();
    _pending[value] = next;
    notifyListeners();
    final c = controller;
    final saved = await switch (value) {
      SkinValue.accent =>
        next == null || (next is String && next.isEmpty)
            ? c.resetAccentColor()
            : c.saveUi(accentColor: next as String),
      SkinValue.background => c.saveUi(backgroundColor: next! as String),
      SkinValue.radius => c.saveUi(
        cornerRadius: next as double?,
        resetCornerRadius: next == null,
      ),
      SkinValue.fontWeight => c.saveFontWeight(next as String?),
      SkinValue.fontSize => c.saveUi(fontSize: next! as double),
      SkinValue.maxWidth => c.saveCandidatePanelMaxWidth(next as double?),
      SkinValue.orientation => c.saveUi(
        orientation: next! as PanelOrientationDto,
        hideCandidatePanel: false,
      ),
      SkinValue.colorScheme => c.saveUi(colorScheme: next! as UiColorSchemeDto),
    };
    if (!saved) _clear();
  }

  @override
  void dispose() {
    _disposed = true;
    _stop();
    controller.removeListener(_changed);
    super.dispose();
  }
}
