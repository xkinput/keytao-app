import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/settings/android_settings.dart';
import 'package:keytao/src/ui/features/settings/keyboard_preview.dart';

void main() {
  test('editing one keyboard setting preserves the entire original DTO', () {
    const original = AndroidImeInputSettingsDto(
      hapticsEnabled: false,
      hapticIntensity: 73,
      enterKeyBehavior: 'newline',
      keyPreviewEnabled: false,
      longPressDelayMs: 420,
      keyboardHeightScale: 115,
      deleteSpeed: 'fast',
      englishMode: 'schema',
      backspaceGestureMode: 'selectThenDelete',
      keyboardHeightDp: 317,
      candidateBarHeightDp: 63,
      swipeThresholdDp: 41.5,
      keySoundEnabled: false,
      keySoundVolume: 37,
      keyHintVisible: false,
      mnemonicHintsEnabled: true,
      flickKeysEnabled: false,
      numberRowEnabled: true,
      candidateFontScale: 1.17,
      doubleSpacePeriodEnabled: false,
      embeddedComposition: true,
      symbolAutoReturn: true,
      phrases: ['Custom phrase'],
      clipboardHistoryEnabled: false,
      clipboardHistoryLimit: 87,
      clipboardSuggestionEnabled: false,
      clipboardSuggestionTimeoutSec: 45,
      clipboardReturnAfterPaste: false,
      clipboardHideSensitive: false,
      floatingPortraitEnabled: true,
      floatingPortraitScale: 91,
      floatingLandscapeEnabled: false,
      floatingLandscapeScale: 63,
      configPath: '/test/keytao/keyboard.yaml',
      reloadStampPath: '/test/keytao/reload',
      message: 'original',
    );
    final submitted = patchAndroidSettings(original, {
      'longPressDelayMs': 812.7,
    });
    expect(
      submitted,
      AndroidImeInputSettingsDto(
        hapticsEnabled: original.hapticsEnabled,
        hapticIntensity: original.hapticIntensity,
        enterKeyBehavior: original.enterKeyBehavior,
        keyPreviewEnabled: original.keyPreviewEnabled,
        longPressDelayMs: 700,
        keyboardHeightScale: original.keyboardHeightScale,
        deleteSpeed: original.deleteSpeed,
        englishMode: original.englishMode,
        backspaceGestureMode: original.backspaceGestureMode,
        keyboardHeightDp: original.keyboardHeightDp,
        candidateBarHeightDp: original.candidateBarHeightDp,
        swipeThresholdDp: original.swipeThresholdDp,
        keySoundEnabled: original.keySoundEnabled,
        keySoundVolume: original.keySoundVolume,
        keyHintVisible: original.keyHintVisible,
        mnemonicHintsEnabled: original.mnemonicHintsEnabled,
        flickKeysEnabled: original.flickKeysEnabled,
        numberRowEnabled: original.numberRowEnabled,
        candidateFontScale: original.candidateFontScale,
        doubleSpacePeriodEnabled: original.doubleSpacePeriodEnabled,
        embeddedComposition: original.embeddedComposition,
        symbolAutoReturn: original.symbolAutoReturn,
        phrases: original.phrases,
        clipboardHistoryEnabled: original.clipboardHistoryEnabled,
        clipboardHistoryLimit: original.clipboardHistoryLimit,
        clipboardSuggestionEnabled: original.clipboardSuggestionEnabled,
        clipboardSuggestionTimeoutSec: original.clipboardSuggestionTimeoutSec,
        clipboardReturnAfterPaste: original.clipboardReturnAfterPaste,
        clipboardHideSensitive: original.clipboardHideSensitive,
        floatingPortraitEnabled: original.floatingPortraitEnabled,
        floatingPortraitScale: original.floatingPortraitScale,
        floatingLandscapeEnabled: original.floatingLandscapeEnabled,
        floatingLandscapeScale: original.floatingLandscapeScale,
        configPath: original.configPath,
        reloadStampPath: original.reloadStampPath,
        message: original.message,
      ),
    );
    final cleared = patchAndroidSettings(original, {
      'symbolAutoReturn': false,
      'phrases': <String>[],
    });
    expect(cleared.symbolAutoReturn, isFalse);
    expect(cleared.phrases, isEmpty);
    final reordered = patchAndroidSettings(original, {
      'phrases': ['Second', 'First'],
    });
    expect(reordered.phrases, ['Second', 'First']);
    expect(reordered.symbolAutoReturn, original.symbolAutoReturn);
    expect(androidDefaults['embeddedComposition'], false);
    expect(androidDefaults['symbolAutoReturn'], false);
    expect(androidDefaults['phrases'], ['谢谢', '好的', '收到', '稍等', '我在路上']);
    final minimum = patchAndroidSettings(original, {
      'clipboardHistoryLimit': -1,
      'clipboardSuggestionTimeoutSec': 0,
    });
    expect(minimum.clipboardHistoryLimit, 10);
    expect(minimum.clipboardSuggestionTimeoutSec, 5);
    final maximum = patchAndroidSettings(original, {
      'clipboardHistoryLimit': 999,
      'clipboardSuggestionTimeoutSec': 999,
    });
    expect(maximum.clipboardHistoryLimit, 200);
    expect(maximum.clipboardSuggestionTimeoutSec, 120);
    final integral = patchAndroidSettings(original, {
      'clipboardHistoryLimit': 75.0,
      'clipboardSuggestionTimeoutSec': 60.0,
    });
    expect(integral.clipboardHistoryLimit, 75);
    expect(integral.clipboardSuggestionTimeoutSec, 60);
    final rounded = patchAndroidSettings(original, {
      'clipboardHistoryLimit': 10 + 49 / 190 * 190,
      'clipboardSuggestionTimeoutSec': 30.5,
    });
    expect(rounded.clipboardHistoryLimit, 59);
    expect(rounded.clipboardSuggestionTimeoutSec, 31);
    for (final invalid in [
      'invalid',
      true,
      double.nan,
      double.infinity,
    ]) {
      final fallback = patchAndroidSettings(original, {
        'clipboardHistoryLimit': invalid,
        'clipboardSuggestionTimeoutSec': invalid,
      });
      expect(fallback.clipboardHistoryLimit, 50);
      expect(fallback.clipboardSuggestionTimeoutSec, 30);
    }
    final defaults = patchAndroidSettings(original, {
      'clipboardHistoryEnabled': 'false',
      'clipboardSuggestionEnabled': 0,
      'clipboardReturnAfterPaste': 'unknown',
      'clipboardHideSensitive': 0,
    });
    expect(defaults.clipboardHistoryEnabled, isTrue);
    expect(defaults.clipboardSuggestionEnabled, isTrue);
    expect(defaults.clipboardReturnAfterPaste, isTrue);
    expect(defaults.clipboardHideSensitive, isTrue);
    final reset = patchAndroidSettings(original, androidDefaults);
    expect(reset.embeddedComposition, isFalse);
    expect(reset.englishMode, 'schema');
    expect(reset.clipboardHistoryEnabled, isTrue);
    expect(reset.clipboardHistoryLimit, 50);
    expect(reset.clipboardSuggestionEnabled, isTrue);
    expect(reset.clipboardSuggestionTimeoutSec, 30);
    expect(reset.clipboardReturnAfterPaste, isTrue);
    expect(reset.clipboardHideSensitive, isTrue);
  });

  test('split keyboard preview ignores non-numeric and out-of-range key gaps without throwing', () {
    final layoutJson = jsonEncode({
      'rows': [
        [
          {'label': 'q', 'weight': 1, 'gapLeft': 'bad', 'gapRight': 5.0},
          {'label': 'w', 'weight': 1, 'gapLeft': -1.0, 'gapRight': true},
          {'label': 'e', 'weight': 1, 'gapLeft': 0.5},
          {'label': 'r', 'weight': 1},
          {'label': 't', 'weight': 1},
          {'label': 'y', 'weight': 1},
          {'label': 'u', 'weight': 1},
        ],
        [
          {'label': '空格', 'weight': 5},
        ],
      ],
    });
    final settings = AndroidImeInputSettingsDto(
      hapticsEnabled: true,
      hapticIntensity: 50,
      enterKeyBehavior: 'newline',
      keyPreviewEnabled: true,
      longPressDelayMs: 300,
      keyboardHeightScale: 100,
      deleteSpeed: 'normal',
      englishMode: 'schema',
      backspaceGestureMode: 'selectThenDelete',
      keyboardHeightDp: 238,
      candidateBarHeightDp: 50,
      swipeThresholdDp: 28,
      keySoundEnabled: false,
      keySoundVolume: 50,
      keyHintVisible: true,
      mnemonicHintsEnabled: false,
      flickKeysEnabled: true,
      numberRowEnabled: false,
      candidateFontScale: 1.0,
      doubleSpacePeriodEnabled: false,
      embeddedComposition: false,
      symbolAutoReturn: false,
      phrases: const [],
      clipboardHistoryEnabled: true,
      clipboardHistoryLimit: 50,
      clipboardSuggestionEnabled: true,
      clipboardSuggestionTimeoutSec: 30,
      clipboardReturnAfterPaste: false,
      clipboardHideSensitive: true,
      floatingPortraitEnabled: false,
      floatingPortraitScale: 100,
      floatingLandscapeEnabled: true,
      floatingLandscapeScale: 100,
      configPath: '',
      reloadStampPath: '',
      keyboardLayoutJson: layoutJson,
      message: '',
    );
    final split = splitKeyboardLayoutForPreview(settings);
    expect(split, isNotNull);
    final decoded = jsonDecode(split!) as Map<String, dynamic>;
    final row0 = (decoded['rows'] as List).first as List;
    final gap = row0.firstWhere(
      (k) => (k as Map<String, dynamic>)['value'] == 'split-gap',
    ) as Map<String, dynamic>;
    // Valid row0 weight = 7 keys + 0.5 valid gap = 7.5; split gap = 7.5 * 0.11 = 0.825.
    expect((gap['weight'] as num).toDouble(), closeTo(0.825, 1e-6));
  });
}
