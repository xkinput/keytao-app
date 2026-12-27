import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/strings.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import 'library_widgets.dart';

/// Name and place of the folder that Rime keeps its user data in.
void showRimeSyncDialog(BuildContext context, AppController controller) {
  controller.refreshRimeSyncSettings();
  showAppDialog<void>(
    context,
    builder: (_) => ListenableBuilder(
      listenable: controller,
      builder: (_, _) => _RimeSyncDialog(controller: controller),
    ),
  );
}

class _RimeSyncDialog extends StatefulWidget {
  const _RimeSyncDialog({required this.controller});
  final AppController controller;

  @override
  State<_RimeSyncDialog> createState() => _RimeSyncDialogState();
}

class _RimeSyncDialogState extends State<_RimeSyncDialog> {
  static final _generatedId = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  );
  final _installationId = TextEditingController();
  final _syncDir = TextEditingController();
  RimeSyncSettingsDto? _settings;

  String _displaySyncDir(RimeSyncSettingsDto? settings) => settings == null
      ? ''
      : settings.syncDir.isEmpty
      ? settings.defaultSyncDir
      : settings.syncDir;

  void _readSettings({bool resetIdDraft = false, bool resetPathDraft = false}) {
    final settings = widget.controller.rimeSyncSettings;
    if (resetIdDraft || settings?.installationId != _settings?.installationId) {
      _installationId.text = settings?.installationId ?? '';
    }
    final syncDir = _displaySyncDir(settings);
    if (resetPathDraft || syncDir != _displaySyncDir(_settings)) {
      _syncDir.text = syncDir;
    }
    _settings = settings;
  }

  @override
  void initState() {
    super.initState();
    _readSettings();
  }

  @override
  void didUpdateWidget(covariant _RimeSyncDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    _readSettings();
  }

  @override
  void dispose() {
    _installationId.dispose();
    _syncDir.dispose();
    super.dispose();
  }

  /// False while the settings are not read yet.
  bool get _hasChanges =>
      _settings != null &&
      (_installationId.text != _settings?.installationId ||
          _syncDir.text != _displaySyncDir(_settings));

  Future<bool> _apply(
    Future<bool> Function() action, {
    bool resetIdDraft = true,
  }) async {
    final previous = widget.controller.rimeSyncSettings;
    if (!await action()) return false;
    if (mounted && !identical(previous, widget.controller.rimeSyncSettings)) {
      setState(
        () => _readSettings(resetIdDraft: resetIdDraft, resetPathDraft: true),
      );
    }
    return true;
  }

  Future<bool> _save() => _apply(
    () => widget.controller.saveRimeSyncSettings(
      _installationId.text,
      _syncDir.text,
    ),
  );

  Future<bool> _saveChanges() async => !_hasChanges || await _save();

  void _submit(String _) {
    if (_hasChanges) _save();
  }

  Future<void> _open(Locale locale) async {
    if (await _saveChanges()) {
      await widget.controller.openRimeSyncDirectory(locale: locale);
    }
  }

  Future<void> _sync() async {
    if (await _saveChanges()) await widget.controller.syncRimeUserData();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final locale = Localizations.localeOf(context);
    final settings = c.rimeSyncSettings;
    final enabled =
        !c.busyOutsideDeployment && !c.rimeSyncLoading && settings != null;
    final lastSyncAt = settings?.lastSyncAt.toInt() ?? 0;
    final lastSyncError = settings?.lastSyncError;
    final folder = AppStrings.syncInstallationId(locale);
    final path = AppStrings.syncDirectory(locale);
    final reset = AppStrings.syncReset(locale);
    return EditGuard(
      dirty: _hasChanges,
      child: DialogPane(
        title: AppStrings.rimeSync(locale),
        actions: [
          AppButton(
            AppStrings.close,
            rank: ButtonRank.ghost,
            onPress: () => EditGuard.close(context),
          ),
          AppButton(
            AppStrings.syncSave(locale),
            onPress: enabled && _hasChanges ? _save : null,
          ),
          AppButton(
            c.rimeSyncing
                ? AppStrings.syncing(locale)
                : AppStrings.syncNow(locale),
            key: const ValueKey('rime-sync-now'),
            rank: ButtonRank.primary,
            busy: c.rimeSyncing,
            onPress: enabled && !c.busy ? _sync : null,
          ),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s16,
          children: [
            _field(
              folder,
              isDefault:
                  _installationId.text == settings?.installationId &&
                  _generatedId.hasMatch(_installationId.text),
              reset: AppButton(
                reset,
                rank: ButtonRank.ghost,
                small: true,
                semanticsLabel: '$reset $folder',
                onPress: enabled ? c.regenerateRimeInstallationId : null,
              ),
              field: AppTextField(
                key: const ValueKey('rime-sync-installation-id'),
                label: folder,
                hideLabel: true,
                controller: _installationId,
                enabled: enabled,
                onChanged: (_) => setState(() {}),
                onSubmitted: _submit,
              ),
            ),
            _field(
              path,
              isDefault:
                  settings?.syncDir == '' &&
                  _syncDir.text == settings?.defaultSyncDir,
              reset: AppButton(
                reset,
                rank: ButtonRank.ghost,
                small: true,
                semanticsLabel: '$reset $path',
                onPress: enabled
                    ? () => _apply(
                        () => c.resetRimeSyncDirectory(settings.installationId),
                        resetIdDraft: false,
                      )
                    : null,
              ),
              field: AppTextField(
                key: const ValueKey('rime-sync-directory'),
                label: path,
                hideLabel: true,
                controller: _syncDir,
                enabled: enabled,
                onChanged: (_) => setState(() {}),
                onSubmitted: _submit,
                trailing: AppIconButton(
                  AppIcons.folderOpen,
                  label: '${AppStrings.syncChoose(locale)} $path',
                  onPress: enabled
                      ? () => _apply(
                          () =>
                              c.pickRimeSyncDirectory(settings.installationId),
                          resetIdDraft: false,
                        )
                      : null,
                ),
              ),
            ),
            Row(
              spacing: AppSpace.s8,
              children: [
                Expanded(
                  child:
                      !c.rimeSyncLoading &&
                          !c.rimeSyncing &&
                          lastSyncError == null &&
                          lastSyncAt != 0
                      ? Text(
                          AppStrings.syncLastAt(
                            locale,
                            DateTime.fromMillisecondsSinceEpoch(lastSyncAt),
                          ),
                          style: AppType.body
                              .merge(AppType.tabular)
                              .copyWith(color: AppPalette.of(context).muted),
                        )
                      : const SizedBox.shrink(),
                ),
                AppButton(
                  AppStrings.syncOpen(locale),
                  rank: ButtonRank.ghost,
                  icon: AppIcons.externalLink,
                  semanticsLabel: '${AppStrings.syncOpen(locale)} $path',
                  onPress: enabled && settings.packageSyncDir.isNotEmpty
                      ? () => _open(locale)
                      : null,
                ),
              ],
            ),
            if (c.rimeSyncLoading || c.rimeSyncing)
              AppProgress(
                label: c.rimeSyncing ? AppStrings.syncing(locale) : '正在读取',
              )
            else if (lastSyncError != null && lastSyncError != c.rimeSyncError)
              NoticeBanner(tone: Tone.error, title: lastSyncError),
            if (c.rimeSyncError case final error?)
              NoticeBanner(tone: Tone.error, title: error),
          ],
        ),
      ),
    );
  }

  Widget _field(
    String label, {
    required bool isDefault,
    required Widget reset,
    required Widget field,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: AppSpace.s4,
    children: [
      Row(
        spacing: AppSpace.s8,
        children: [
          Expanded(
            child: Row(
              spacing: AppSpace.s8,
              children: [
                Flexible(
                  child: ExcludeSemantics(
                    child: Text(
                      label,
                      style: AppType.label.copyWith(
                        color: AppPalette.of(context).muted,
                      ),
                    ),
                  ),
                ),
                if (isDefault)
                  StatusBadge(
                    AppStrings.syncDefault(Localizations.localeOf(context)),
                  ),
              ],
            ),
          ),
          reset,
        ],
      ),
      field,
    ],
  );
}
