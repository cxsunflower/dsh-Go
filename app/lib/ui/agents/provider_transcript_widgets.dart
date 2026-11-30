// Reusable native DSH widgets shared between `CollaborationMemberPage` and
// `AgentConversationView`.
//
// Everything in this file paints strictly from the ambient DSH theme
// (`Theme.of(context)`, `DshColors.of(context)`, `DshSurfaces.of(context)`) and
// reuses real DSH chat components (`UserBubble`, `MarkdownBody`,
// `MessageSelection`, `ReplyActionRow`, `Composer`, `StatusChip`, `ToolGlyph`,
// `StreamRow`, `LongTextWell`). Raw CLI terminal palettes live separately in
// `CollaborationTerminalView`.

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';
import '../../state/collaboration_state.dart';
import '../../state/terminal_state.dart';
import '../chat/composer.dart';
import '../chat/render/long_text.dart';
import '../chat/render/markdown_body.dart';
import '../chat/widgets/message_actions.dart';
import '../chat/widgets/message_selection.dart';
import '../chat/widgets/stream_row.dart';
import '../chat/widgets/thinking_pill.dart' show thinkingPreview;
import '../chat/widgets/user_bubble.dart';
import '../common/expand_reveal.dart';
import '../common/segmented_pill.dart';
import '../common/status_chip.dart';
import '../common/think_glyph.dart';
import '../common/tool_glyph.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'agent_brand_mark.dart';
import 'provider_theme.dart';

const _kToolOutputMaxHeight = 280.0;
const _kLongWellCharThreshold = 600;
const _kLongWellNewlineThreshold = 10;

/// Framed offline provider identity mark backed by [AgentBrandMark].
class ProviderMark extends StatelessWidget {
  const ProviderMark({super.key, required this.spec, required this.agent, this.size = 34});

  final ProviderVisualSpec spec;
  final CollaborationAgent? agent;
  final double size;

  @override
  Widget build(BuildContext context) => AgentBrandMark(
    agentId: agent?.id ?? spec.agentId,
    size: size,
    framed: true,
  );
}

/// Compact status pill backed by native DSH [StatusChip].
class ProviderStatusPill extends StatelessWidget {
  const ProviderStatusPill({super.key, required this.spec, required this.status, this.labelOverride});

  final ProviderVisualSpec spec;
  final String status;
  final String? labelOverride;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final (defaultLabel, tone) = switch (status) {
      'running' || 'active' || 'live' => (l10n.collabStatusRunning, StatusTone.busy),
      'completed' || 'done' => (l10n.collabStatusCompleted, StatusTone.ok),
      'failed' || 'error' => (l10n.collabStatusFailed, StatusTone.error),
      'cancelled' || 'canceled' => (l10n.collabStatusCancelled, StatusTone.idle),
      'pending' => (l10n.collabStatusPending, StatusTone.warn),
      'idle' || 'stopped' || 'historic' || 'archived' || 'draft' => (l10n.collabStatusPending, StatusTone.idle),
      _ => (l10n.collabStatusUnknown, StatusTone.idle),
    };
    return StatusChip(tone: tone, label: labelOverride ?? defaultLabel);
  }
}

/// Compact native DSH metadata pill (model, mode, workspace, upstream ref).
class ProviderMetaChip extends StatelessWidget {
  const ProviderMetaChip({
    super.key,
    required this.spec,
    required this.label,
    this.icon,
    this.trailingIcon,
    this.onTap,
  });

  final ProviderVisualSpec spec;
  final String label;
  final IconData? icon;
  final IconData? trailingIcon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);
    final interactive = onTap != null;
    final chip = GlassSurface(
      tier: GlassTier.pill,
      stadium: true,
      onTap: onTap,
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 12, color: interactive ? scheme.primary : dsh.textTertiary),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(
                fontWeight: interactive ? FontWeight.w600 : FontWeight.w500,
                color: interactive ? scheme.onSurface : scheme.onSurfaceVariant,
              ),
            ),
          ),
          if (trailingIcon != null) ...[
            const SizedBox(width: 3),
            Icon(trailingIcon, size: 12, color: dsh.textTertiary),
          ],
        ],
      ),
    );
    if (!interactive) return chip;
    return Semantics(button: true, child: chip);
  }
}

/// Two-way DSH capsule segmented switcher (Chat/Transcript vs CLI/Terminal),
/// matching [SegmentedPill] styling while preserving per-segment action keys.
class ProviderSurfaceSwitcher<T> extends StatelessWidget {
  const ProviderSurfaceSwitcher({
    super.key,
    required this.spec,
    required this.value,
    required this.leftValue,
    required this.leftIcon,
    required this.leftLabel,
    required this.leftKey,
    required this.rightValue,
    required this.rightIcon,
    required this.rightLabel,
    required this.rightKey,
    required this.onChanged,
  });

  final ProviderVisualSpec spec;
  final T value;
  final T leftValue;
  final IconData leftIcon;
  final String leftLabel;
  final Key leftKey;
  final T rightValue;
  final IconData rightIcon;
  final String rightLabel;
  final Key rightKey;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final track = dark ? Colors.white.withValues(alpha: 0.07) : scheme.onSurface.withValues(alpha: 0.06);
    final thumb = dark ? Colors.white.withValues(alpha: 0.2) : Colors.white;
    final duration = AppMotion.of(context, AppMotion.quick);
    final baseStyle = SegmentedPill.labelStyle(context);

    Widget tab(T target, IconData icon, String label, Key key) {
      final selected = value == target;
      final fg = selected ? scheme.onSurface : scheme.onSurfaceVariant;
      return Expanded(
        child: Semantics(
          button: true,
          selected: selected,
          inMutuallyExclusiveGroup: true,
          child: Material(
            type: MaterialType.transparency,
            shape: const StadiumBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: key,
              onTap: () {
                if (!selected) HapticFeedback.selectionClick();
                onChanged(target);
              },
              customBorder: const StadiumBorder(),
              child: AnimatedContainer(
                duration: duration,
                curve: AppMotion.std,
                constraints: const BoxConstraints(minHeight: 30),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: ShapeDecoration(
                  color: selected ? thumb : Colors.transparent,
                  shape: const StadiumBorder(),
                  shadows: selected && !dark
                      ? [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.08),
                            blurRadius: 6,
                            offset: const Offset(0, 1),
                          ),
                        ]
                      : null,
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(icon, size: 15, color: fg),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: baseStyle.copyWith(
                          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                          color: fg,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    return DecoratedBox(
      decoration: ShapeDecoration(color: track, shape: const StadiumBorder()),
      child: Padding(
        padding: const EdgeInsets.all(SegmentedPill.inset),
        child: Row(
          children: [
            tab(leftValue, leftIcon, leftLabel, leftKey),
            tab(rightValue, rightIcon, rightLabel, rightKey),
          ],
        ),
      ),
    );
  }
}

/// Quiet, compact native DSH affordance while a task is running so
/// terminal-only confirmations and streaming output stay one tap away.
class ProviderRunningTerminalBanner extends StatelessWidget {
  const ProviderRunningTerminalBanner({
    super.key,
    required this.spec,
    required this.onOpenTerminal,
    this.buttonKey,
    this.actionLabel,
  });

  final ProviderVisualSpec spec;
  final VoidCallback onOpenTerminal;
  final Key? buttonKey;
  final String? actionLabel;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppSpace.gutter, AppSpace.sm, AppSpace.gutter, 0),
      child: GlassSurface(
        tier: GlassTier.card,
        borderRadius: AppShape.radiusMd,
        padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
        child: Row(
          children: [
            Icon(AppIcons.terminal, size: 15, color: dsh.textTertiary),
            const SizedBox(width: AppSpace.sm),
            Expanded(
              child: Text(
                l10n.collabRunningTerminalHint,
                style: theme.textTheme.bodySmall?.copyWith(height: 1.35, color: scheme.onSurfaceVariant),
              ),
            ),
            const SizedBox(width: AppSpace.xs),
            TextButton(
              key: buttonKey,
              onPressed: onOpenTerminal,
              style: TextButton.styleFrom(
                foregroundColor: scheme.primary,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                visualDensity: VisualDensity.compact,
                shape: const StadiumBorder(),
                textStyle: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
              child: Text(actionLabel ?? l10n.collabViewTerminal),
            ),
          ],
        ),
      ),
    );
  }
}

/// Renders one [CollaborationItem] using native DSH chat components:
/// [UserBubble] for user turns, collapsible [StreamRow] + [ThinkGlyph] for
/// safe user-facing reasoning summaries, frameless [MarkdownBody] with native
/// [MessageSelection] and [ReplyActionRow] (copy / select text menu) for
/// assistant replies, [ToolGlyph] + verbatim tool-name chip + code well for
/// tools/results, and quiet [StreamRow]-aligned blocks for stream and error
/// records.
class ProviderTranscriptItemView extends StatelessWidget {
  const ProviderTranscriptItemView({
    super.key,
    required this.spec,
    required this.agent,
    required this.item,
    required this.stepNumber,
    required this.isLast,
    this.errorFallbackLabel,
    this.streamFallbackLabel,
  });

  static Key assistantActionsKey(String itemId) =>
      ValueKey<String>('provider-transcript-assistant-actions-$itemId');

  static Key reasoningToggleKey(String itemId) =>
      ValueKey<String>('provider-transcript-reasoning-toggle-$itemId');

  static Key reasoningBodyKey(String itemId) =>
      ValueKey<String>('provider-transcript-reasoning-body-$itemId');

  final ProviderVisualSpec spec;
  final CollaborationAgent? agent;
  final CollaborationItem item;
  final int stepNumber;
  final bool isLast;
  final String? errorFallbackLabel;
  final String? streamFallbackLabel;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return switch (item.kind) {
      'user' => SizedBox(
        width: double.infinity,
        child: UserBubble(text: item.text),
      ),
      'reasoning' => _TranscriptReasoningRow(
        key: ValueKey<String>('provider-transcript-reasoning-${item.id}'),
        item: item,
      ),
      'tool' => _TranscriptToolRow(item: item),
      'tool-result' => _TranscriptToolResultRow(item: item),
      'error' => _TranscriptErrorRow(
        item: item,
        fallbackLabel: errorFallbackLabel ?? l10n.collabTaskError,
      ),
      'stream' || 'status' || 'system' => _TranscriptStreamRow(
        item: item,
        fallbackLabel: streamFallbackLabel ?? 'stream',
      ),
      _ => _TranscriptAssistantBody(item: item),
    };
  }
}

/// Collapsible user-facing reasoning summary row following the native DSH
/// [StreamRow] + [ThinkGlyph] + [ExpandReveal] anatomy while staying strictly
/// distinct from assistant final answers (no [ReplyActionRow]).
class _TranscriptReasoningRow extends StatefulWidget {
  const _TranscriptReasoningRow({super.key, required this.item});

  final CollaborationItem item;

  @override
  State<_TranscriptReasoningRow> createState() => _TranscriptReasoningRowState();
}

class _TranscriptReasoningRowState extends State<_TranscriptReasoningRow> {
  bool _expanded = false;
  Widget? _body;

  Object get _storageId => ('provider-transcript-reasoning-expanded', widget.item.id);

  @override
  void initState() {
    super.initState();
    _loadExpanded();
  }

  @override
  void didUpdateWidget(_TranscriptReasoningRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.id != widget.item.id) {
      _loadExpanded();
      _body = null;
    }
  }

  void _loadExpanded() {
    final saved = PageStorage.maybeOf(context)?.readState(context, identifier: _storageId);
    _expanded = saved is bool ? saved : false;
  }

  void _toggle() {
    final next = !_expanded;
    PageStorage.maybeOf(context)?.writeState(context, next, identifier: _storageId);
    setState(() => _expanded = next);
  }

  @override
  Widget build(BuildContext context) {
    final displayText = widget.item.text.trim();
    if (displayText.isEmpty) return const SizedBox.shrink();

    final l10n = context.l10n;
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final dark = theme.brightness == Brightness.dark;
    final label = widget.item.title.trim().isEmpty ? l10n.chatThinking : widget.item.title.trim();
    final preview = _expanded ? '' : thinkingPreview(displayText);
    final detailStyle = StreamRow.detail(context);

    final header = Row(
      children: [
        SizedBox.square(
          dimension: StreamRow.lead,
          child: DecoratedBox(
            decoration: ShapeDecoration(
              color: accent.withValues(alpha: dark ? 0.18 : 0.10),
              shape: Squircle.border(StreamRow.lead * 0.32),
            ),
            child: Center(child: ThinkGlyph(size: 15, color: accent)),
          ),
        ),
        const SizedBox(width: StreamRow.gap),
        if (preview.isNotEmpty) ...[
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 140),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: StreamRow.label(context),
            ),
          ),
          const StreamDot(),
          Expanded(
            child: ShaderMask(
              blendMode: BlendMode.dstIn,
              shaderCallback: (rect) {
                final fadeStart = rect.width <= 40 ? 0.0 : ((rect.width - 40) / rect.width).clamp(0.0, 1.0);
                return LinearGradient(
                  colors: const [Colors.black, Colors.transparent],
                  stops: [fadeStart, 1],
                ).createShader(rect);
              },
              child: Text(
                preview,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.clip,
                style: detailStyle,
              ),
            ),
          ),
        ] else
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: StreamRow.label(context),
            ),
          ),
        const SizedBox(width: 4),
        StreamChevron(open: _expanded),
      ],
    );

    if (_expanded) {
      _body = StreamThread(
        child: Padding(
          key: ProviderTranscriptItemView.reasoningBodyKey(widget.item.id),
          padding: const EdgeInsets.only(top: 4, bottom: 8),
          child: SelectionArea(
            child: MarkdownBody(
              text: displayText,
              secondary: true,
              selectable: false,
            ),
          ),
        ),
      );
    }

    final semanticsLabel = preview.isEmpty ? label : '$label, $preview';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          key: ProviderTranscriptItemView.reasoningToggleKey(widget.item.id),
          button: true,
          expanded: _expanded,
          label: semanticsLabel,
          hint: _expanded ? l10n.commonCollapse : null,
          excludeSemantics: true,
          onTap: _toggle,
          child: StreamRowFrame(
            onTap: _toggle,
            child: header,
          ),
        ),
        ExpandReveal(
          open: _expanded,
          child: _body ?? const SizedBox.shrink(),
        ),
      ],
    );
  }
}

class _TranscriptAssistantBody extends StatelessWidget {
  const _TranscriptAssistantBody({required this.item});

  final CollaborationItem item;

  Future<void> _menu(BuildContext context, String text) async {
    final action = await showMessageMenu(
      context,
      text: text,
      actions: const [MessageAction.copy, MessageAction.selectText],
    );
    if (!context.mounted || action == null) return;
    switch (action) {
      case MessageAction.copy:
        await copyMessage(context, text);
      case MessageAction.selectText:
        await showSelectTextSheet(context, text, markdown: true);
      case MessageAction.quote ||
          MessageAction.share ||
          MessageAction.readAloud ||
          MessageAction.regenerate ||
          MessageAction.branch ||
          MessageAction.edit:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final dsh = DshColors.of(context);
    final title = item.title.trim();
    final rawText = item.text;
    final hasText = rawText.trim().isNotEmpty;
    if (title.isEmpty && !hasText) return const SizedBox.shrink();
    final displayText = rawText.trimRight();

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (title.isNotEmpty) ...[
          Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppType.eyebrow(color: dsh.textTertiary),
          ),
          if (hasText) const SizedBox(height: AppSpace.xs),
        ],
        if (hasText) ...[
          MessageSelection(
            text: rawText,
            onMore: () => _menu(context, rawText),
            child: MarkdownBody(text: displayText, selectable: false),
          ),
          ReplyActionRow(
            key: ProviderTranscriptItemView.assistantActionsKey(item.id),
            text: () => rawText,
            onMore: () => _menu(context, rawText),
          ),
        ],
      ],
    );

    if (!hasText) return content;
    return Semantics(
      container: true,
      explicitChildNodes: true,
      onLongPress: () => _menu(context, rawText),
      child: content,
    );
  }
}

class _TranscriptToolRow extends StatelessWidget {
  const _TranscriptToolRow({required this.item});

  final CollaborationItem item;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final dsh = DshColors.of(context);
    final toolName = item.title.isEmpty ? l10n.collabTranscriptTool : item.title;
    final detail = item.text.trim();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            ToolGlyph(name: _toolGlyphName(toolName), size: StreamRow.lead),
            const SizedBox(width: StreamRow.gap),
            Flexible(
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  color: dsh.codeWellHeader,
                  shape: Squircle.border(
                    AppShape.xs,
                    side: BorderSide(color: dsh.codeWellBorder, width: 0.5),
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  child: Text(
                    toolName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppType.monoLabel(color: dsh.codeWellFg, weight: FontWeight.w600),
                  ),
                ),
              ),
            ),
          ],
        ),
        if (detail.isNotEmpty) ...[
          const SizedBox(height: 6),
          StreamThread(
            child: _TranscriptCodeWell(title: toolName, text: detail),
          ),
        ],
      ],
    );
  }
}

class _TranscriptToolResultRow extends StatelessWidget {
  const _TranscriptToolResultRow({required this.item});

  final CollaborationItem item;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final dsh = DshColors.of(context);
    final title = item.title.isEmpty ? l10n.collabTranscriptToolResult : item.title;
    final output = item.text.trim();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            StreamLead(child: Icon(AppIcons.completed, size: 15, color: dsh.success)),
            const SizedBox(width: StreamRow.gap),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppType.monoLabel(color: dsh.textTertiary, weight: FontWeight.w600),
              ),
            ),
          ],
        ),
        if (output.isNotEmpty) ...[
          const SizedBox(height: 4),
          StreamThread(
            child: _TranscriptCodeWell(title: title, text: output),
          ),
        ],
      ],
    );
  }
}

class _TranscriptErrorRow extends StatelessWidget {
  const _TranscriptErrorRow({required this.item, required this.fallbackLabel});

  final CollaborationItem item;
  final String fallbackLabel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final title = item.title.trim().isEmpty ? fallbackLabel : item.title.trim();
    final detail = item.text.trim();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            SizedBox.square(
              dimension: StreamRow.lead,
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  color: dsh.dangerContainer,
                  shape: Squircle.border(StreamRow.lead * 0.32),
                ),
                child: Icon(AppIcons.error, size: StreamRow.lead * 0.6, color: dsh.onDangerContainer),
              ),
            ),
            const SizedBox(width: StreamRow.gap),
            Expanded(
              child: Text(
                title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600, color: dsh.danger),
              ),
            ),
          ],
        ),
        if (detail.isNotEmpty) ...[
          const SizedBox(height: 6),
          Padding(
            padding: const EdgeInsets.only(left: StreamRow.indent),
            child: _TranscriptCodeWell(
              title: title,
              text: detail,
              borderColor: dsh.danger.withValues(alpha: 0.35),
            ),
          ),
        ],
      ],
    );
  }
}

class _TranscriptStreamRow extends StatelessWidget {
  const _TranscriptStreamRow({required this.item, required this.fallbackLabel});

  final CollaborationItem item;
  final String fallbackLabel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final title = item.title.trim().isEmpty ? fallbackLabel : item.title.trim();
    final detail = item.text.trim();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            StreamLead(child: Icon(AppIcons.terminal, size: 15, color: dsh.textTertiary)),
            const SizedBox(width: StreamRow.gap),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppType.monoLabel(color: dsh.textTertiary, weight: FontWeight.w600),
              ),
            ),
          ],
        ),
        if (detail.isNotEmpty) ...[
          const SizedBox(height: 4),
          StreamThread(
            child: _TranscriptCodeWell(
              title: title,
              text: detail,
              textColor: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }
}

class _TranscriptCodeWell extends StatelessWidget {
  const _TranscriptCodeWell({
    required this.title,
    required this.text,
    this.textColor,
    this.borderColor,
  });

  final String title;
  final String text;
  final Color? textColor;
  final Color? borderColor;

  bool get _isLong =>
      text.length > _kLongWellCharThreshold || '\n'.allMatches(text).length > _kLongWellNewlineThreshold;

  @override
  Widget build(BuildContext context) {
    final dsh = DshColors.of(context);
    final style = AppType.monoSmall(color: textColor ?? dsh.codeWellFg);
    final body = _isLong
        ? LongTextWell(title: title, text: text, style: style, maxHeight: _kToolOutputMaxHeight)
        : Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            child: SizedBox(
              width: double.infinity,
              child: SelectableText(text, style: style),
            ),
          );

    return DecoratedBox(
      decoration: ShapeDecoration(
        color: dsh.codeWellBg,
        shape: RoundedSuperellipseBorder(
          borderRadius: AppShape.radiusMd,
          side: BorderSide(color: borderColor ?? dsh.codeWellBorder, width: 0.5),
        ),
      ),
      child: Squircle.clip(radius: AppShape.md, child: body),
    );
  }
}

/// Maps external provider tool names to DSH [ToolGlyph] icon/category keys
/// without altering the verbatim tool name displayed to the user.
String _toolGlyphName(String raw) {
  final norm = raw.trim().toLowerCase();
  return switch (norm) {
    'bash' || 'pwsh' || 'shell' || 'shell_command' || 'exec_command' || 'run_command' || 'commandexecution' => 'bash',
    'read' || 'read_file' || 'view_file' => 'read',
    'edit' ||
    'write' ||
    'write_file' ||
    'write_to_file' ||
    'apply_patch' ||
    'replace_file_content' ||
    'multi_replace_file_content' => 'edit',
    'grep' || 'grep_search' || 'glob' || 'find_by_name' || 'search' => 'grep',
    'web_fetch' || 'web_search' || 'search_web' || 'read_url_content' => 'web_search',
    'agent' || 'task' || 'subagent' || 'invoke_subagent' => 'subagent',
    _ => norm,
  };
}

/// Shared native DSH composer bar used by both live collaboration task pages
/// and standalone external agent conversations (draft & live modes).
class ProviderComposerBar extends StatelessWidget {
  const ProviderComposerBar({
    super.key,
    required this.spec,
    required this.agent,
    required this.controller,
    required this.canType,
    required this.hint,
    required this.onSend,
    this.busy = false,
    this.onChanged,
    this.showTerminalShortcut = false,
    this.onOpenTerminal,
    this.terminalState,
    this.onTakeOver,
    this.onUnlockReadOnly,
    this.onReconnect,
    this.fieldKey,
    this.sendKey,
    this.terminalShortcutKey,
    this.terminalTooltip,
    this.topBanner,
  });

  final ProviderVisualSpec spec;
  final CollaborationAgent? agent;
  final TextEditingController controller;
  final bool canType;
  final String hint;
  final VoidCallback? onSend;
  final bool busy;
  final ValueChanged<String>? onChanged;
  final bool showTerminalShortcut;
  final VoidCallback? onOpenTerminal;
  final TaskTerminalState? terminalState;
  final VoidCallback? onTakeOver;
  final VoidCallback? onUnlockReadOnly;
  final VoidCallback? onReconnect;
  final Key? fieldKey;
  final Key? sendKey;
  final Key? terminalShortcutKey;
  final String? terminalTooltip;
  final Widget? topBanner;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final bottom = MediaQuery.paddingOf(context).bottom;
    final state = terminalState;
    final takenByOther = state?.takenByOther ?? false;
    final readOnlyLocked = state != null && state.phase == TerminalPhase.live && state.readOnlyLocked;
    final disconnected =
        state != null && state.phase == TerminalPhase.disconnected && !state.offline && state.supported;

    return Padding(
      padding: EdgeInsets.fromLTRB(AppSpace.floatInset, AppSpace.xs, AppSpace.floatInset, AppSpace.sm + bottom),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: AppSpace.floatingWidth),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (topBanner != null) ...[
                topBanner!,
                const SizedBox(height: AppSpace.sm),
              ],
              if (takenByOther && onTakeOver != null)
                _ComposerNoticeStrip(
                  message: l10n.collabTerminalOtherController,
                  actionLabel: l10n.collabTerminalTakeControl,
                  onAction: onTakeOver!,
                )
              else if (readOnlyLocked && onUnlockReadOnly != null)
                _ComposerNoticeStrip(
                  message: l10n.collabTerminalReadOnlyLock,
                  actionLabel: l10n.collabTerminalUnlockInput,
                  onAction: onUnlockReadOnly!,
                )
              else if (disconnected && onReconnect != null)
                _ComposerNoticeStrip(
                  message: state.message ?? l10n.botsTerminalDisconnected,
                  actionLabel: l10n.botsTerminalReconnect,
                  onAction: onReconnect!,
                ),
              Composer(
                controller: controller,
                connected: true,
                running: false,
                busy: busy,
                readOnly: !canType || onSend == null,
                placeholder: hint,
                onChanged: onChanged,
                onSend: () => onSend?.call(),
                onStop: () {},
                maxLines: Composer.linesFor(context),
                fieldKey: fieldKey,
                sendKey: sendKey,
                accessory: showTerminalShortcut && onOpenTerminal != null
                    ? _TerminalShortcutKey(
                        key: terminalShortcutKey,
                        tooltip: terminalTooltip ?? l10n.collabViewTerminal,
                        onPressed: onOpenTerminal!,
                      )
                    : null,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TerminalShortcutKey extends StatelessWidget {
  const _TerminalShortcutKey({
    super.key,
    required this.tooltip,
    required this.onPressed,
  });

  final String tooltip;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        label: tooltip,
        excludeSemantics: true,
        onTap: onPressed,
        child: Material(
          color: scheme.onSurface.withValues(alpha: 0.06),
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onPressed,
            customBorder: const CircleBorder(),
            child: SizedBox.square(
              dimension: 36,
              child: Icon(AppIcons.terminal, size: 18, color: scheme.onSurfaceVariant),
            ),
          ),
        ),
      ),
    );
  }
}

class _ComposerNoticeStrip extends StatelessWidget {
  const _ComposerNoticeStrip({
    required this.message,
    required this.actionLabel,
    required this.onAction,
  });

  final String message;
  final String actionLabel;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpace.sm),
      child: GlassSurface(
        tier: GlassTier.card,
        borderRadius: AppShape.radiusMd,
        padding: const EdgeInsets.fromLTRB(12, 4, 6, 4),
        child: Row(
          children: [
            Expanded(
              child: Text(
                message,
                style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
              ),
            ),
            TextButton(
              onPressed: onAction,
              style: TextButton.styleFrom(
                foregroundColor: scheme.primary,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                minimumSize: const Size(0, 30),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                shape: const StadiumBorder(),
              ),
              child: Text(actionLabel),
            ),
          ],
        ),
      ),
    );
  }
}

String providerErrorText(Object error) => switch (error) {
  DshRemoteException(:final message, :final code) => message.isNotEmpty ? message : code,
  _ => error.toString(),
};
