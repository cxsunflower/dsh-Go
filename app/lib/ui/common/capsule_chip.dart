// The quiet filter capsule used where a filter has too
// many options for a SegmentedPill (plugin categories, phone brands).

import 'package:flutter/material.dart';

/// 筛选胶囊:未选是很淡的底,选中是墨色实心(筛选不是主操作,不用品牌色)。
/// 放在横向滚动的一行里,彼此间距 8。
class CapsuleChoiceChip extends StatelessWidget {
  const CapsuleChoiceChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onSelected,
    this.icon,
    this.avatar,
    this.materialTapTargetSize = MaterialTapTargetSize.shrinkWrap,
  });

  final String label;
  final bool selected;
  final VoidCallback? onSelected;

  /// A small mark before the label, for a capsule of another kind in the row.
  final IconData? icon;

  /// Custom leading mark (such as a provider logo); wins over [icon].
  final Widget? avatar;

  /// Touch target sizing. Defaults to [MaterialTapTargetSize.shrinkWrap] for
  /// compact horizontal filter bars; pass [MaterialTapTargetSize.padded] on
  /// modal/form option rows to preserve full 48dp clickable & semantics bounds.
  final MaterialTapTargetSize materialTapTargetSize;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final padded = materialTapTargetSize == MaterialTapTargetSize.padded;
    return Theme(
      // The chip's Material paints canvasColor under the fill; in dark mode
      // that opaque canvas hides the card the 7% white should sit on.
      data: dark ? theme.copyWith(canvasColor: Colors.transparent) : theme,
      child: ChoiceChip(
        label: Text(label),
        avatar: avatar ?? (icon == null ? null : Icon(icon, size: 14, color: selected ? scheme.surface : scheme.primary)),
        selected: selected,
        showCheckmark: false,
        onSelected: onSelected == null ? null : (_) => onSelected!(),
        shape: const StadiumBorder(),
        side: BorderSide.none,
        visualDensity: padded ? VisualDensity.standard : VisualDensity.compact,
        materialTapTargetSize: materialTapTargetSize,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        backgroundColor: dark ? Colors.white.withValues(alpha: 0.07) : scheme.onSurface.withValues(alpha: 0.05),
        selectedColor: scheme.onSurface,
        labelStyle: theme.textTheme.labelLarge?.copyWith(
          fontSize: 13,
          color: selected ? scheme.surface : scheme.onSurfaceVariant,
        ),
      ),
    );
  }
}
