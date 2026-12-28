import 'package:pure_music/core/design_tokens.dart';
import 'package:pure_music/core/settings.dart';
import 'package:pure_music/core/setting_action_state.dart';
import 'package:pure_music/component/settings_tile.dart';
import 'package:pure_music/core/hotkeys.dart';
import 'package:pure_music/core/utils.dart';
import 'package:pure_music/library/audio_library.dart';
import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

class ArtistSeparatorEditor extends StatelessWidget {
  const ArtistSeparatorEditor({super.key});

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '艺术家分隔符',
      action: FilledButton.icon(
        icon: const Icon(Symbols.edit),
        label: const Text('编辑分隔符'),
        onPressed: () {
          showDialog<void>(
            context: context,
            builder: (context) => const _ArtistSeparatorEditDialog(),
          );
        },
      ),
    );
  }
}

class FeatArtistSplitSwitch extends StatefulWidget {
  const FeatArtistSplitSwitch({super.key});

  @override
  State<FeatArtistSplitSwitch> createState() => _FeatArtistSplitSwitchState();
}

class _FeatArtistSplitSwitchState extends State<FeatArtistSplitSwitch> {
  bool _saving = false;

  Future<void> _setEnabled(bool value) async {
    if (_saving) return;
    final settings = AppSettings.instance;
    final previous = settings.enableFeatArtistSplit;
    setState(() {
      _saving = true;
      settings.enableFeatArtistSplit = value;
      settings.syncArtistSplitPattern();
    });
    final saved = await settings.saveSettings();
    if (!saved) {
      settings.enableFeatArtistSplit = previous;
      settings.syncArtistSplitPattern();
      if (mounted) {
        setState(() => _saving = false);
        showTextOnSnackBar('保存合作艺人拆分失败', variant: ToastVariant.error);
      }
      return;
    }
    await AudioLibrary.initFromIndex();
    if (mounted) setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '合作艺人拆分',
      subtitle: '把 feat. / ft. / featuring 当成分隔，两边需要空格',
      action: Switch(
        value: AppSettings.instance.enableFeatArtistSplit,
        onChanged: _saving ? null : _setEnabled,
      ),
    );
  }
}

class _ArtistSeparatorEditDialog extends StatefulWidget {
  const _ArtistSeparatorEditDialog();

  @override
  State<_ArtistSeparatorEditDialog> createState() =>
      __ArtistSeparatorEditDialogState();
}

class __ArtistSeparatorEditDialogState
    extends State<_ArtistSeparatorEditDialog> {
  final appSettings = AppSettings.instance;
  late final List<String> separators = uniqueTextListItems(
    appSettings.artistSeparator,
  );
  final currEditController = TextEditingController();
  bool editing = false;

  bool get _canAddArtistSeparator {
    return canAddUniqueTextListItem(
      existingItems: separators,
      input: currEditController.text,
      isSaving: false,
    );
  }

  bool get _hasSeparatorChanges {
    final original = appSettings.artistSeparator;
    if (separators.length != original.length) return true;
    for (var i = 0; i < separators.length; i++) {
      if (separators[i] != original[i]) return true;
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    currEditController.addListener(_onEditingTextChanged);
  }

  void _onEditingTextChanged() {
    if (editing) setState(() {});
  }

  void _addArtistSeparator() {
    final separator = currEditController.text.trim();
    if (!_canAddArtistSeparator) return;

    setState(() {
      separators.add(separator);
      editing = false;
      currEditController.clear();
    });
  }

  void _removeArtistSeparator(String separator) {
    setState(() {
      separators.remove(separator);
    });
  }

  void _toggleEditingSeparator() {
    setState(() {
      if (editing) {
        editing = false;
        currEditController.clear();
      } else {
        editing = true;
      }
    });
  }

  Widget _buildSeparatorTile(String separator) {
    return Material(
      type: MaterialType.transparency,
      shape: RoundedRectangleBorder(borderRadius: AppRadius.smCircular),
      clipBehavior: Clip.hardEdge,
      child: ListTile(
        title: Text(separator),
        trailing: IconButton(
          tooltip: '移除',
          onPressed: () => _removeArtistSeparator(separator),
          icon: const Icon(Symbols.remove_circle),
        ),
      ),
    );
  }

  Widget _buildEditingTile() {
    return Material(
      type: MaterialType.transparency,
      shape: RoundedRectangleBorder(borderRadius: AppRadius.smCircular),
      clipBehavior: Clip.hardEdge,
      child: ListTile(
        title: Focus(
          onFocusChange: HotkeysHelper.onFocusChanges,
          child: TextField(
            controller: currEditController,
            autofocus: true,
            decoration: InputDecoration(
              labelText: '新的分隔符',
              suffixIcon: IconButton(
                tooltip: '添加',
                onPressed: _canAddArtistSeparator ? _addArtistSeparator : null,
                icon: const Icon(Symbols.done),
              ),
            ),
            onSubmitted: (_) {
              if (_canAddArtistSeparator) _addArtistSeparator();
            },
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    currEditController.removeListener(_onEditingTextChanged);
    currEditController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final size = MediaQuery.sizeOf(context);
    final width = (size.width - 48.0).clamp(300.0, 420.0).toDouble();
    final height = (size.height - 96.0).clamp(300.0, 420.0).toDouble();
    final canApplyChanges = canSaveListSettingChanges(
      isEditing: editing,
      isSaving: false,
      hasChanges: _hasSeparatorChanges,
    );

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(
        horizontal: 24.0,
        vertical: 24.0,
      ),
      shape: RoundedRectangleBorder(borderRadius: AppRadius.mdCircular),
      child: SizedBox(
        width: width,
        height: height,
        child: Padding(
          padding: const EdgeInsets.all(16.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _dialogHeader(scheme),
              Expanded(child: _separatorList()),
              const SizedBox(height: 16.0),
              _dialogActions(context, canApplyChanges),
            ],
          ),
        ),
      ),
    );
  }

  Widget _dialogHeader(ColorScheme scheme) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 16.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '管理艺术家分隔符',
            style: TextStyle(
              color: scheme.onSurface,
              fontSize: AppType.sectionTitle,
              fontWeight: AppType.weightBold,
            ),
          ),
          Text(
            '${separators.length} 个分隔符',
            style: TextStyle(
              color: scheme.onSurfaceVariant,
              fontSize: AppType.caption,
            ),
          ),
        ],
      ),
    );
  }

  Widget _separatorList() {
    if (separators.isEmpty && !editing) {
      return const _EmptySeparatorState();
    }
    return ListView(
      children: [
        ...separators.map(_buildSeparatorTile),
        if (editing) _buildEditingTile(),
      ],
    );
  }

  Widget _dialogActions(BuildContext context, bool canApplyChanges) {
    return OverflowBar(
      alignment: MainAxisAlignment.end,
      spacing: 8.0,
      overflowSpacing: 8.0,
      children: [
        TextButton.icon(
          onPressed: _toggleEditingSeparator,
          icon: Icon(editing ? Symbols.close : Symbols.add),
          label: Text(editing ? '取消新增' : '新增'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton.icon(
          onPressed: !canApplyChanges ? null : () => _saveSeparators(context),
          icon: const Icon(Symbols.check),
          label: const Text('确定'),
        ),
      ],
    );
  }

  Future<void> _saveSeparators(BuildContext context) async {
    final oldSeparators = List<String>.from(appSettings.artistSeparator);
    appSettings.artistSeparator = List.from(separators);
    appSettings.syncArtistSplitPattern();
    final saved = await appSettings.saveSettings();
    if (!saved) {
      appSettings.artistSeparator = oldSeparators;
      appSettings.syncArtistSplitPattern();
      if (context.mounted) {
        showTextOnSnackBar('保存艺术家分隔符失败', variant: ToastVariant.error);
      }
      return;
    }
    await AudioLibrary.initFromIndex();
    if (context.mounted) {
      Navigator.pop(context);
    }
  }
}

class _EmptySeparatorState extends StatelessWidget {
  const _EmptySeparatorState();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Center(
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 20.0, vertical: 28.0),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
          borderRadius: AppRadius.mdCircular,
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Symbols.group, size: 40.0, color: scheme.onSurfaceVariant),
            const SizedBox(height: 12.0),
            Text(
              '还没有分隔符',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: scheme.onSurface,
                fontWeight: AppType.weightSemibold,
              ),
            ),
            const SizedBox(height: 4.0),
            Text(
              '没有分隔符时，艺术家名称不会被拆开',
              textAlign: TextAlign.center,
              style: TextStyle(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}
