import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:pure_music/core/design_tokens.dart';

class PresetChipData {
  const PresetChipData({required this.name, required this.selected});

  final String name;
  final bool selected;
}

/// 均衡器上方的预设下拉。收起时只占一行。
class SoundPresetMenu extends StatelessWidget {
  const SoundPresetMenu({
    super.key,
    required this.presets,
    required this.onSelected,
    required this.onSave,
    this.enabled = true,
  });

  final List<PresetChipData> presets;
  final ValueChanged<int> onSelected;
  final VoidCallback onSave;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final selected = presets.indexWhere((preset) => preset.selected);
    final label = selected >= 0 ? presets[selected].name : '自定义';
    return MenuAnchor(
      menuChildren: [
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 420),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < presets.length; i++)
                  MenuItemButton(
                    onPressed: enabled ? () => onSelected(i) : null,
                    leadingIcon: SizedBox(
                      width: 18,
                      child: presets[i].selected
                          ? Icon(Symbols.check, size: 18, color: scheme.primary)
                          : null,
                    ),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 220),
                      child: Text(
                        presets[i].name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                const Divider(),
                MenuItemButton(
                  onPressed: enabled ? onSave : null,
                  leadingIcon: const Icon(Symbols.bookmark_add, size: 18),
                  child: const Text('保存当前为预设'),
                ),
              ],
            ),
          ),
        ),
      ],
      builder: (context, controller, child) {
        return InkWell(
          onTap: enabled
              ? () => controller.isOpen ? controller.close() : controller.open()
              : null,
          borderRadius: AppRadius.smCircular,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '预设',
                  style: TextStyle(
                    color: scheme.onSurfaceVariant,
                    fontSize: AppType.caption,
                  ),
                ),
                const SizedBox(width: 10),
                Text(
                  label,
                  style: TextStyle(
                    color: enabled ? scheme.onSurface : scheme.onSurfaceVariant,
                    fontSize: AppType.caption,
                    fontWeight: AppType.weightMedium,
                  ),
                ),
                Icon(
                  Symbols.expand_more,
                  size: 18,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
