import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../../app/controller.dart';
import '../../../../rust/api/core.dart' as core;
import '../../../../rust/api/types.dart';
import '../system_font_picker.dart';
import 'theme_fields.dart';
import 'theme_view.dart';

class _PreviewSignal extends ChangeNotifier {
  void fire() => notifyListeners();
}

/// The open theme and the changes that are not saved yet. They belong to one
/// theme and to one appearance each.
///
/// The core saves field by field and every write reloads the input method, so
/// nothing is written before [save].
class ThemeDraft extends ChangeNotifier {
  ThemeDraft(this.controller)
    : mobile = controller.isMobile,
      _revision = controller.themeLibraryRevision,
      _skinRevision = controller.skinRevision,
      _canSaveTheme = controller.canSaveTheme {
    final settings = _settings = controller.uiSettings;
    previewEmbedded = settings?.effectiveEmbeddedComposition ?? false;
    _storage = storageReady;
    if (settings?.effectiveColorScheme == EffectiveColorSchemeDto.dark) {
      _target = 'dark';
    }
    controller.addListener(_changed);
    unawaited(_load());
  }

  final AppController controller;
  final _preview = _PreviewSignal();

  /// Fires on preview-only updates (live slider/color drag, hover, touch,
  /// key-press demo) so only [ThemeEditorStage] rebuilds instead of the entire
  /// field grid.
  Listenable get previewListenable => _preview;
  Json? _snapshot;
  ThemeView? _view;
  final _saved = <String, ThemeView>{};

  /// By appearance and path. Null takes the value out of the theme.
  final _edits = <(String, String), Object?>{};

  /// Under the finger: shown, but not part of the draft yet.
  Map<String, Object?>? _live;
  Map<String, Object?>? _queued;
  Timer? _timer;

  ImeUiSettingsDto? _settings;
  int _revision;
  int _skinRevision;
  bool _canSaveTheme;
  bool _storage = false, _loading = false, _pending = false, _disposed = false;
  Future<void>? _saving;
  String _target = 'light';

  /// The platform of the shown settings.
  bool mobile;

  /// 翻页预览模式 of the PC preview.
  bool previewEmbedded = false;

  /// The field that was touched last, and the one under the pointer.
  String? _active, _hovered;

  /// The field that was opened from the preview.
  ThemeField? opened;

  /// Counts up to play the effect of a pressed key.
  int demo = 0;

  /// The key of the preview that was pressed last.
  (int, int)? pressedKey;

  String? error;

  /// Counts up with every [error], also with the same one again.
  int failures = 0;

  bool get storageReady => !controller.isAndroid || controller.storageReady;
  bool get saving => _saving != null;

  /// Null until the theme is loaded.
  ThemeView? get view => _view;
  bool get enabled => _view != null && !saving;
  bool get dirty => _edits.isNotEmpty;
  int get changes => _edits.length;
  bool get canSave => dirty && enabled && controller.canSaveTheme;

  String get id => jsonAt(_snapshot, 'source.meta.id') as String? ?? '';
  String get name => jsonAt(_snapshot, 'source.meta.name') as String? ?? '';
  bool get builtIn => id.startsWith('keytao.');

  int changesIn(ThemeCategory category) => {
    for (final field in category.fields)
      for (final target in targets)
        if (field.paths.any((path) => _edits.containsKey((target, path))))
          (target, field),
  }.length;

  /// Both appearances, or the only one that the theme has.
  List<String> get targets {
    if (_snapshot case final snapshot?) {
      final light = jsonAt(snapshot, 'resolvedLight.ui.effectiveColorScheme');
      final dark = jsonAt(snapshot, 'resolvedDark.ui.effectiveColorScheme');
      if (light == dark) return [light == 'dark' ? 'dark' : 'light'];
    }
    return const ['light', 'dark'];
  }

  String get target => _target;
  set target(String target) {
    _target = target;
    _endLive();
    _resolve();
    _notify();
  }

  void showPlatform({required bool mobile}) {
    if (this.mobile == mobile) return;
    this.mobile = mobile;
    _active = _hovered = opened = null;
    _endLive();
    _resolve();
    _notify();
  }

  /// The platform of this device may ignore some settings.
  bool supports(String path) =>
      mobile != controller.isMobile ||
      (jsonAt(_snapshot, 'capabilities.supportedFields') as List).contains(
        path,
      );

  Object? value(String path) => _view!.value(path, mobile: mobile);
  String color(String path) => _view!.color(path, mobile: mobile);
  Json get look => _view!.look;
  double number(String path, [double fallback = 0]) =>
      (value(path) as num?)?.toDouble() ?? fallback;

  /// Whether 恢复默认 would change something.
  bool overrides(Iterable<String> paths) => builtIn
      ? paths.any((path) => _edits.containsKey((_target, path)))
      : paths.any((path) => _view!.own(path) != null);

  /// What the preview marks: the part that a field changes.
  String? get marked => _live?.keys.first ?? _hovered ?? _active;
  String? get active => _active;

  void touch(String path) {
    if (_active == path) return;
    _active = path;
    _notifyPreview();
  }

  void hover(String path, {required bool over}) {
    if (!over && _hovered != path) return;
    final next = over ? path : null;
    if (_hovered == next) return;
    _hovered = next;
    _notifyPreview();
  }

  /// Marks a field that was opened from the preview, or none.
  void open(ThemeField? field) {
    opened = field;
    _active = field?.at;
    _notify();
  }

  void press((int, int) key) {
    if (pressedKey == key) return;
    pressedKey = key;
    _notifyPreview();
  }

  void playDemo() {
    demo++;
    _notifyPreview();
  }

  void showEmbedded(bool embedded) {
    previewEmbedded = embedded;
    _notify();
  }

  /// Shows [values] while a finger moves, at most every 80 ms.
  void show(Map<String, Object?> values) {
    if (!enabled) return;
    _queued = values;
    _timer ??= Timer(const Duration(milliseconds: 80), () {
      _timer = null;
      final live = _live = _queued!;
      _queued = null;
      _touchAll(live);
      if (_resolve()) {
        _notifyPreview();
      } else {
        _notify();
      }
    });
  }

  /// Ends [show] without a change.
  void cancel() {
    if (_live == null && _queued == null) return;
    final hadLive = _live != null;
    final hadError = error != null;
    _endLive();
    if (!hadLive && !hadError) return;
    error = null;
    _resolve();
    if (hadError) {
      _notify();
    } else {
      _notifyPreview();
    }
  }

  void _endLive() {
    _timer?.cancel();
    _timer = null;
    _live = _queued = null;
  }

  void _touchAll(Map<String, Object?> values) {
    _active = values.keys.first;
    if (values.keys.any(isPressEffect)) demo++;
  }

  /// Makes [values] part of the draft. Null means the default of the theme.
  void set(Map<String, Object?> values) {
    if (!enabled) return;
    _endLive();
    final before = {..._edits};
    values.forEach(_put);
    _touchAll(values);
    error = null;
    if (!_resolve()) {
      _edits
        ..clear()
        ..addAll(before);
      final refused = error;
      _resolve();
      error = refused;
      failures++;
    }
    _notify();
  }

  void _put(String path, Object? value) => _putFor(_target, path, value);

  void _putFor(String mode, String path, Object? value) {
    _edits.remove((mode, path));
    final other = mode == 'light' ? 'dark' : 'light';
    // Taken out for the other appearance, the value is missing here too.
    final removed =
        _edits.containsKey((other, path)) && _edits[(other, path)] == null;
    final saved = _saved[mode] ??= _resolved(_source, mode);
    final same = value == null
        ? saved.own(path) == null
        : !removed && _same(value, saved.value(path, mobile: mobile));
    if (!same) _edits[(mode, path)] = value;
  }

  /// Font families currently used in either light or dark mode of this draft.
  List<String> fontFamiliesInUse() {
    if (_snapshot == null) return const [];
    final source = _draftSource();
    final result = <String>[];
    for (final mode in targets) {
      final family =
          _resolved(source, mode).value('common.font.family', mobile: mobile)
              as String?;
      if (family != null && family.isNotEmpty) result.add(family);
    }
    return result;
  }

  /// Replaces a deleted imported font with the default font across light and
  /// dark appearances of the open draft and refreshes the preview immediately.
  void clearDeletedFont(String deletedFamily) {
    if (_disposed || _snapshot == null || deletedFamily.isEmpty) return;
    _endLive();
    final source = _draftSource();
    var changed = false;
    for (final mode in targets) {
      final current =
          _resolved(source, mode).value('common.font.family', mobile: mobile)
              as String? ??
          '';
      if (!fontFamilyMatches(current, deletedFamily)) continue;
      _putFor(mode, 'common.font.family', '');
      changed = true;
    }
    if (!changed) return;
    _saved.clear();
    error = null;
    _resolve();
    _notify();
  }

  static bool _same(Object? a, Object? b) {
    if (a is num && b is num) return (a - b).abs() < 1e-6;
    if (themeHex(a) case final hex when hex.isNotEmpty) {
      return hex == themeHex(b);
    }
    if (a is List && b is List) {
      return a.length == b.length &&
          a.indexed.every((stop) => _same(stop.$2, b[stop.$1]));
    }
    // A theme without a picture says nothing, or an empty text.
    return a == b || a == '' && b == null;
  }

  void discard() {
    _edits.clear();
    _endLive();
    error = null;
    _resolve();
    _notify();
    if (_pending) unawaited(_load());
  }

  Json get _source => _snapshot!['source'] as Json;

  ThemeView _resolved(Json source, String target) =>
      ThemeView(source, target, controller.resolveThemeEditorPreview);

  Json _draftSource() {
    final source = copyJson(_source);
    for (final MapEntry(key: (target, path), :value) in _edits.entries) {
      editThemeSource(source, target, path, value);
    }
    return source;
  }

  /// Brings [view] up to date. False when the core refuses a value.
  bool _resolve() {
    if (_snapshot == null) return true;
    if (!targets.contains(_target)) _target = targets.single;
    final source = _draftSource();
    _live?.forEach(
      (path, value) => editThemeSource(source, _target, path, value),
    );
    try {
      _view = _resolved(source, _target);
      _loadFonts();
      return true;
    } catch (failure) {
      error = errorText(failure);
      return false;
    }
  }

  /// The list of fonts says which weights a font has.
  void _loadFonts() {
    final family = jsonAt(_view!.look, 'font.effectiveFamily') as String?;
    final fonts = SystemFontCatalog.forController(controller);
    if (family == null || family.isEmpty || fonts.families != null) return;
    unawaited(
      fonts.list().then<void>((_) => _notify(), onError: (Object _) {}),
    );
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _notifyPreview() {
    if (!_disposed) _preview.fire();
  }

  void _changed() {
    var reResolve = false;
    var changed = false;
    if (_skinRevision != controller.skinRevision) {
      _skinRevision = controller.skinRevision;
      _saved.clear();
      reResolve = true;
      changed = true;
    }
    if (!identical(_settings, controller.uiSettings) ||
        _revision != controller.themeLibraryRevision ||
        _storage != storageReady) {
      _settings = controller.uiSettings;
      // A new name changes nothing else.
      _revision = controller.themeLibraryRevision;
      _storage = storageReady;
      _pending = true;
      changed = true;
    }
    if (_canSaveTheme != controller.canSaveTheme) {
      _canSaveTheme = controller.canSaveTheme;
      changed = true;
    }
    if (reResolve && _snapshot != null) {
      _resolve();
    }
    if (_pending && !_loading && !saving && !controller.savingTheme) {
      unawaited(_load());
    }
    if (changed) {
      _notify();
    } else {
      // Preview-only controller updates (e.g. candidate preview or voice toggle)
      // refresh the stage without rebuilding the entire field grid.
      _notifyPreview();
    }
  }

  void retry() {
    error = null;
    unawaited(_load());
  }

  Future<void> _load() async {
    if (_disposed || !storageReady || _loading || saving) return;
    _pending = false;
    _loading = true;
    // The first page is being built.
    scheduleMicrotask(_notify);
    try {
      final snapshot = await controller.getThemeEditor();
      if (_disposed) return;
      final same = jsonAt(snapshot, 'source.meta.id') == id;
      if (dirty && !same) {
        // Another theme is in use now. The draft stays with its own.
        _pending = true;
      } else {
        _accept(snapshot);
      }
    } catch (failure) {
      _failed(failure);
    } finally {
      _loading = false;
      _notify();
    }
  }

  void _accept(Json snapshot) {
    _snapshot = snapshot;
    _saved.clear();
    if (!_resolve()) failures++;
  }

  /// Writes the draft. Changes that could not be written stay in it.
  Future<bool> save() async {
    if (!dirty || !enabled) return !dirty;
    final run = _saving = _write();
    error = null;
    _notify();
    await run;
    _saving = null;
    _notify();
    if (_pending && !_disposed) unawaited(_load());
    return !dirty;
  }

  /// Ends when nothing is being written.
  Future<void> get idle async => _saving;

  /// Shows a failure of something else, such as an import.
  void fail(Object failure) {
    _failed(failure);
    _notify();
  }

  void _failed(Object failure) {
    error = errorText(failure);
    failures++;
  }

  void clearError() {
    error = null;
    _notify();
  }

  /// The theme as the library knows it. That is not always [id]: a theme.yaml
  /// that was edited by hand is shown as a new theme, which gets its file with
  /// the next write. Until then there is only the one it was made from.
  Future<String> libraryId() async {
    final themes = await core.getThemeLibrary();
    return themes
        .firstWhere(
          (theme) => theme.id == id,
          orElse: () => themes.firstWhere((theme) => theme.current),
        )
        .id;
  }

  /// Whether the next write goes into this theme, with or without a file of
  /// its own.
  Future<bool> _inUse() async {
    final shown = await controller.getThemeEditor();
    if (jsonAt(shown, 'source.meta.id') == id) return true;
    // Edited by hand since it was opened.
    return (await core.getThemeLibrary()).any(
      (theme) => theme.current && theme.id == id,
    );
  }

  Future<void> _write() async {
    _endLive();
    try {
      if (!await _inUse()) {
        final own = id;
        await controller.themeLibraryAction(
          () => core.applyTheme(id: own),
          refresh: true,
          appliedThemeId: own,
        );
      }
      while (dirty) {
        final (target, path, value, leaves) = _nextWrite();
        final snapshot = await controller.updateThemeEditor(
          target: target,
          path: path,
          value: value,
        );
        for (final leaf in leaves) {
          _edits.remove((target, leaf));
        }
        if (_disposed) return;
        _accept(snapshot);
      }
    } catch (failure) {
      _failed(failure);
    }
  }

  /// The core takes the four sides of a padding, or family and weight of a
  /// font, in one write.
  (String, String, Object?, List<String>) _nextWrite() {
    final (target, path) = _edits.keys.first;
    Object? edit(String path) => _edits[(target, path)];
    const panel = 'pc.panel.', font = 'common.font';
    if (path.startsWith('${panel}padding')) {
      final sides = [
        for (final side in paddingSides)
          if (_edits.containsKey((target, '$panel$side'))) side,
      ];
      return (
        target,
        '${panel}padding',
        {for (final side in sides) side: edit('$panel$side')},
        [for (final side in sides) '$panel$side'],
      );
    }
    final family = edit('$font.family'), weight = edit('$font.weight');
    if (path.startsWith(font) && family != null && weight != null) {
      return (
        target,
        font,
        {'family': family, 'weight': weight},
        ['$font.family', '$font.weight'],
      );
    }
    return (target, path, edit(path), [path]);
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    controller.removeListener(_changed);
    _preview.dispose();
    super.dispose();
  }
}
