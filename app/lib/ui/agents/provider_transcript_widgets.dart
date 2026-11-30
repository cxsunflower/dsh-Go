// Reusable native DSH widgets shared between `CollaborationMemberPage` and
// `AgentConversationView`.
//
// Everything in this file paints strictly from the ambient DSH theme
// (`Theme.of(context)`, `DshColors.of(context)`, `DshSurfaces.of(context)`) and
// reuses real DSH chat components (`UserBubble`, `MarkdownBody`,
// `MessageSelection`, `ReplyActionRow`, `Composer`, `StatusChip`, `ToolGlyph`,
// `StreamRow`, `LongTextWell`). Raw CLI terminal palettes live separately in
// `CollaborationTerminalView`.

import 'dart:async';
import 'dart:math' as math;

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/collaboration_state.dart';
import '../../state/provider_transcript_state.dart';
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
import '../common/scroll_to_bottom.dart';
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

  static Key toolToggleKey(String itemId) =>
      ValueKey<String>('provider-transcript-tool-toggle-$itemId');

  static Key toolBodyKey(String itemId) =>
      ValueKey<String>('provider-transcript-tool-body-$itemId');

  static Key toolResultToggleKey(String itemId) =>
      ValueKey<String>('provider-transcript-tool-result-toggle-$itemId');

  static Key toolResultBodyKey(String itemId) =>
      ValueKey<String>('provider-transcript-tool-result-body-$itemId');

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
      'tool' => _TranscriptToolRow(
        key: ValueKey<String>('provider-transcript-tool-${item.id}'),
        item: item,
      ),
      'tool-result' => _TranscriptToolResultRow(
        key: ValueKey<String>('provider-transcript-tool-result-${item.id}'),
        item: item,
      ),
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

/// Supplies owner + conversation/task scope and expansion memory to descendant
/// [ProviderTranscriptItemView] rows so expanded tool, tool-result, and
/// reasoning states survive Chat/CLI switches and revisits while staying
/// isolated per host identity.
class ProviderTranscriptScope extends InheritedWidget {
  const ProviderTranscriptScope({
    super.key,
    required this.scope,
    required this.memory,
    required super.child,
  });

  final ProviderTranscriptScopeKey scope;
  final ProviderTranscriptViewMemory memory;

  static ProviderTranscriptScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ProviderTranscriptScope>();

  @override
  bool updateShouldNotify(ProviderTranscriptScope oldWidget) =>
      oldWidget.scope != scope || !identical(oldWidget.memory, memory);
}

/// Shared scrollable touch transcript surface for external agent conversations
/// and collaboration member panes.
///
/// Opens at the latest items on first visit, restores the prior reading
/// position per `(ownerKey, conversationKey)` across Chat/CLI switching and
/// revisits, follows live updates while pinned (including same-ID text growth
/// and constant-length 256-item sliding windows), preserves the visible anchor
/// and offset while reading older items, surfaces a native jump-to-bottom
/// control with a new-output indicator, ignores unchanged polls, and never
/// fights an active user scroll.
class ProviderTranscriptListView extends ConsumerWidget {
  const ProviderTranscriptListView({
    super.key,
    required this.ownerKey,
    required this.conversationKey,
    required this.spec,
    required this.agent,
    required this.items,
    required this.itemKeyPrefix,
    this.listKey,
    this.padding = const EdgeInsets.fromLTRB(AppSpace.gutter, AppSpace.md, AppSpace.gutter, AppSpace.lg),
    this.errorFallbackLabel,
    this.streamFallbackLabel,
    this.footer,
  });

  static const jumpToBottomKey = ValueKey<String>('provider-transcript-jump-to-bottom');
  static const newOutputIndicatorKey = ValueKey<String>('provider-transcript-new-output-dot');

  final String ownerKey;
  final String conversationKey;
  final ProviderVisualSpec spec;
  final CollaborationAgent? agent;
  final List<CollaborationItem> items;
  final String itemKeyPrefix;
  final Key? listKey;
  final EdgeInsets padding;
  final String? errorFallbackLabel;
  final String? streamFallbackLabel;
  final Widget? footer;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final memory = ref.watch(providerTranscriptViewMemoryProvider);
    final scope = (ownerKey: ownerKey, conversationKey: conversationKey);
    return ProviderTranscriptScope(
      scope: scope,
      memory: memory,
      child: _ProviderTranscriptViewport(
        key: ValueKey<String>('provider-transcript-scope::$ownerKey::$conversationKey'),
        scope: scope,
        memory: memory,
        spec: spec,
        agent: agent,
        items: items,
        itemKeyPrefix: itemKeyPrefix,
        listKey: listKey,
        padding: padding,
        errorFallbackLabel: errorFallbackLabel,
        streamFallbackLabel: streamFallbackLabel,
        footer: footer,
      ),
    );
  }
}

class _ProviderTranscriptViewport extends StatefulWidget {
  const _ProviderTranscriptViewport({
    super.key,
    required this.scope,
    required this.memory,
    required this.spec,
    required this.agent,
    required this.items,
    required this.itemKeyPrefix,
    required this.listKey,
    required this.padding,
    required this.errorFallbackLabel,
    required this.streamFallbackLabel,
    required this.footer,
  });

  final ProviderTranscriptScopeKey scope;
  final ProviderTranscriptViewMemory memory;
  final ProviderVisualSpec spec;
  final CollaborationAgent? agent;
  final List<CollaborationItem> items;
  final String itemKeyPrefix;
  final Key? listKey;
  final EdgeInsets padding;
  final String? errorFallbackLabel;
  final String? streamFallbackLabel;
  final Widget? footer;

  @override
  State<_ProviderTranscriptViewport> createState() => _ProviderTranscriptViewportState();
}

class _ProviderTranscriptViewportState extends State<_ProviderTranscriptViewport> {
  final _centerKey = GlobalKey();
  final _beforeKey = GlobalKey();
  final _topPaddingKey = GlobalKey();
  final _showJump = ValueNotifier<bool>(false);
  final _hasNew = ValueNotifier<bool>(false);

  late final _scroll = TopBoundedScrollController(
    leadingBoundary: _leadingBoundary,
    afterBoundsAdjustment: _layoutAdjustment,
  );
  late final _physics = FollowBottomScrollPhysics(() => _pinned && !_held && _fingers == 0);

  late List<CollaborationItem> _items;
  ProviderTranscriptTailFingerprint? _cachedFingerprint;
  Map<String, int> _idToIndex = const {};
  String? _beforeEndKey;

  bool _pinned = true;
  bool _held = false;
  int _fingers = 0;
  bool _goingUp = false;
  bool _followWaiting = false;
  bool _followNow = false;
  bool _followScheduled = false;

  bool _initialPositionApplied = false;
  bool _snapToBottomOnNextLayout = false;
  double? _pendingAnchorTopRestore;
  double? _pendingExtentAfter;
  ({String id, bool isBefore, double edgeOffset})? _pendingAnchorCorrection;

  double _viewportHeight = 0;
  double? _lastViewportHeight;

  bool get _userHasList => _fingers > 0 || (_scroll.hasClients && _scroll.position.isScrollingNotifier.value);

  int get _split {
    final key = _beforeEndKey;
    if (key == null) return 0;
    final index = _idToIndex[key];
    return index == null ? 0 : index + 1;
  }

  @override
  void initState() {
    super.initState();
    _items = List<CollaborationItem>.unmodifiable(widget.items);
    _rebuildIndex();
    final saved = widget.memory.readingPosition(widget.scope);
    if (saved == null || saved.pinned) {
      _pinned = true;
      _beforeEndKey = _items.isEmpty ? null : _items.last.id;
      _hasNew.value = false;
      _showJump.value = false;
    } else {
      _pinned = false;
      final changedWhileAway = saved.fingerprint != null && saved.fingerprint != _currentFingerprint();
      _hasNew.value = saved.hasNewOutput || changedWhileAway;
      _showJump.value = true;
      final anchorId = saved.anchorItemId;
      final anchorIndex = anchorId == null ? null : _idToIndex[anchorId];
      if (anchorIndex != null) {
        _beforeEndKey = anchorIndex == 0 ? null : _items[anchorIndex - 1].id;
        _pendingAnchorTopRestore = saved.anchorTopOffset ?? 0.0;
      } else {
        _beforeEndKey = _items.isEmpty ? null : _items.last.id;
        _pendingExtentAfter = saved.extentAfter;
      }
    }
    _afterFrame(_syncAfterInitialLayout);
  }

  @override
  void didUpdateWidget(_ProviderTranscriptViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (sameTranscriptItems(_items, widget.items)) return;

    final newItems = List<CollaborationItem>.unmodifiable(widget.items);
    final newIds = <String>{for (final item in newItems) item.id};
    final visibleAnchor = !_pinned ? _captureVisibleAnchor(allowedIds: newIds) : null;
    final fallbackExtentAfter = (!_pinned && _scroll.hasClients && _scroll.position.hasContentDimensions)
        ? math.max(0.0, _scroll.position.maxScrollExtent - _scroll.position.pixels)
        : null;

    _items = newItems;
    _cachedFingerprint = null;
    _rebuildIndex();
    _held = false;

    final splitEvicted = _beforeEndKey != null && !_idToIndex.containsKey(_beforeEndKey);

    if (_pinned) {
      if (splitEvicted) {
        _beforeEndKey = _items.isEmpty ? null : _items.last.id;
        if (!_userHasList) {
          _snapToBottomOnNextLayout = true;
        }
      }
      if (_userHasList) {
        _followWaiting = true;
      } else {
        _follow();
      }
      _afterFrame(_saveSnapshot);
    } else {
      if (visibleAnchor != null) {
        if (splitEvicted) {
          final idx = _idToIndex[visibleAnchor.id]!;
          _beforeEndKey = idx == 0 ? null : _items[idx - 1].id;
          _pendingAnchorTopRestore = visibleAnchor.top;
        } else {
          _pendingAnchorCorrection = (
            id: visibleAnchor.id,
            isBefore: visibleAnchor.isBefore,
            edgeOffset: visibleAnchor.edgeOffset,
          );
        }
      } else if (splitEvicted) {
        _beforeEndKey = _items.isEmpty ? null : _items.last.id;
        _pendingExtentAfter = fallbackExtentAfter;
      }
      _afterFrame(() {
        if (!_pinned) {
          _hasNew.value = true;
          if (!_atBottom(24)) {
            _showJump.value = true;
          }
        }
        _saveSnapshot();
      });
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    _showJump.dispose();
    _hasNew.dispose();
    super.dispose();
  }

  void _rebuildIndex() {
    final map = <String, int>{};
    for (var i = 0; i < _items.length; i++) {
      map[_items[i].id] = i;
    }
    _idToIndex = map;
  }

  int? _indexForItemKey(Key key) {
    if (key is! ValueKey<String>) return null;
    final raw = key.value;
    final prefix = widget.itemKeyPrefix;
    if (!raw.startsWith(prefix)) return null;
    return _idToIndex[raw.substring(prefix.length)];
  }

  void _afterFrame(VoidCallback action) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) action();
    });
  }

  void _syncAfterInitialLayout() {
    if (!_scroll.hasClients || !_scroll.position.hasContentDimensions) return;
    if (!_pinned && _atBottom(24)) {
      _pinned = true;
      _showJump.value = false;
      _hasNew.value = false;
    } else if (!_pinned) {
      _showJump.value = !_atBottom(24);
    }
    _saveSnapshot();
  }

  double? _leadingBoundary() {
    final before = _beforeKey.currentContext?.findRenderObject();
    final top = _topPaddingKey.currentContext?.findRenderObject();
    if (before is! RenderSliver || top is! RenderSliver) return null;
    final rows = before.geometry?.scrollExtent;
    final pad = top.geometry?.scrollExtent;
    if (rows == null || pad == null) return null;
    return _viewportHeight - rows - pad;
  }

  double _layoutAdjustment(double minScrollExtent, double maxScrollExtent, double pixels, bool hasContentDimensions) {
    if (!hasContentDimensions && !_initialPositionApplied) {
      _initialPositionApplied = true;
      if (_pendingAnchorTopRestore case final top?) {
        _pendingAnchorTopRestore = null;
        return (_viewportHeight - top).clamp(minScrollExtent, maxScrollExtent) - pixels;
      }
      if (_pendingExtentAfter case final after?) {
        _pendingExtentAfter = null;
        return (maxScrollExtent - after).clamp(minScrollExtent, maxScrollExtent) - pixels;
      }
      return maxScrollExtent - pixels;
    }
    if (_snapToBottomOnNextLayout) {
      _snapToBottomOnNextLayout = false;
      return maxScrollExtent - pixels;
    }
    if (_pendingAnchorTopRestore case final top?) {
      _pendingAnchorTopRestore = null;
      return (_viewportHeight - top).clamp(minScrollExtent, maxScrollExtent) - pixels;
    }
    if (_pendingExtentAfter case final after?) {
      _pendingExtentAfter = null;
      return (maxScrollExtent - after).clamp(minScrollExtent, maxScrollExtent) - pixels;
    }
    if (_pendingAnchorCorrection case final anchor?) {
      _pendingAnchorCorrection = null;
      final actualEdge = _laidOutAnchorEdge(anchor.id, isBefore: anchor.isBefore, pixels: pixels);
      if (actualEdge != null) {
        final target = (pixels + (actualEdge - anchor.edgeOffset)).clamp(minScrollExtent, maxScrollExtent);
        return target - pixels;
      }
    }
    if (minScrollExtent == maxScrollExtent && pixels != minScrollExtent) {
      return minScrollExtent - pixels;
    }
    return 0;
  }

  /// Reads an item's viewport-relative edge strictly from sliver `layoutOffset`
  /// (safe inside `RenderViewport.performLayout`, without accessing child sizes
  /// or paint transforms).
  double? _laidOutAnchorEdge(String itemId, {required bool isBefore, required double pixels}) {
    final sliver = (isBefore ? _beforeKey : _centerKey).currentContext?.findRenderObject();
    if (sliver is! RenderSliverMultiBoxAdaptor) return null;
    final split = _split;
    for (RenderBox? child = sliver.firstChild; child != null; child = sliver.childAfter(child)) {
      final data = child.parentData;
      if (data is! SliverMultiBoxAdaptorParentData || data.index == null || data.layoutOffset == null) continue;
      final at = isBefore ? split - 1 - data.index! : split + data.index!;
      if (at < 0 || at >= _items.length) continue;
      if (_items[at].id == itemId) {
        return isBefore ? _viewportHeight - pixels - data.layoutOffset! : _viewportHeight - pixels + data.layoutOffset!;
      }
    }
    return null;
  }

  ({String id, double top, bool isBefore, double edgeOffset})? _captureVisibleAnchor({Set<String>? allowedIds}) {
    if (!_scroll.hasClients || !_scroll.position.hasContentDimensions) return null;
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) return null;
    final pixels = _scroll.position.pixels;
    final centerSliver = _centerKey.currentContext?.findRenderObject();
    final beforeSliver = _beforeKey.currentContext?.findRenderObject();

    final candidates = <({int index, String id, double top, double bottom, bool isBefore, double edgeOffset})>[];
    void collect(RenderObject? sliver, {required bool isBefore}) {
      if (sliver is! RenderSliverMultiBoxAdaptor) return;
      final split = _split;
      for (RenderBox? child = sliver.firstChild; child != null; child = sliver.childAfter(child)) {
        final data = child.parentData;
        if (data is! SliverMultiBoxAdaptorParentData ||
            data.index == null ||
            data.layoutOffset == null ||
            !child.hasSize) {
          continue;
        }
        final at = isBefore ? split - 1 - data.index! : split + data.index!;
        if (at < 0 || at >= _items.length) continue;
        final double top;
        final double bottom;
        final double edgeOffset;
        if (isBefore) {
          bottom = _viewportHeight - pixels - data.layoutOffset!;
          top = bottom - child.size.height;
          edgeOffset = bottom;
        } else {
          top = _viewportHeight - pixels + data.layoutOffset!;
          bottom = top + child.size.height;
          edgeOffset = top;
        }
        if (bottom <= 0 || top >= _viewportHeight) continue;
        final id = _items[at].id;
        if (allowedIds != null && !allowedIds.contains(id)) continue;
        candidates.add((index: at, id: id, top: top, bottom: bottom, isBefore: isBefore, edgeOffset: edgeOffset));
      }
    }

    collect(beforeSliver, isBefore: true);
    collect(centerSliver, isBefore: false);
    if (candidates.isEmpty) return null;
    candidates.sort((a, b) => a.index.compareTo(b.index));
    final first = candidates.first;
    return (id: first.id, top: first.top, isBefore: first.isBefore, edgeOffset: first.edgeOffset);
  }

  bool _atBottom([double slop = 24]) {
    if (!_scroll.hasClients || !_scroll.position.hasContentDimensions) return true;
    final p = _scroll.position;
    return p.maxScrollExtent - p.pixels <= slop;
  }

  ProviderTranscriptTailFingerprint _currentFingerprint() =>
      _cachedFingerprint ??= providerTranscriptTailFingerprint(_items);

  void _saveSnapshot() {
    if (!_scroll.hasClients || !_scroll.position.hasContentDimensions) return;
    final p = _scroll.position;
    if (_pinned) {
      widget.memory.saveReadingPosition(
        widget.scope,
        const ProviderTranscriptScrollSnapshot(pinned: true),
      );
      return;
    }
    final anchor = _captureVisibleAnchor();
    widget.memory.saveReadingPosition(
      widget.scope,
      ProviderTranscriptScrollSnapshot(
        pinned: false,
        anchorItemId: anchor?.id,
        anchorTopOffset: anchor?.top,
        extentAfter: math.max(0.0, p.maxScrollExtent - p.pixels),
        hasNewOutput: _hasNew.value,
        fingerprint: _currentFingerprint(),
      ),
    );
  }

  void _follow() {
    if (_followScheduled) return;
    _followScheduled = true;
    var attempts = 0;
    void step(Duration _) {
      if (!mounted || !_scroll.hasClients || !_pinned) {
        _followScheduled = false;
        return;
      }
      final p = _scroll.position;
      if (_followNow) {
        _followNow = false;
        p.jumpTo(p.pixels);
      } else if (_userHasList) {
        _followScheduled = false;
        _followWaiting = true;
        return;
      }
      if (p.pixels != p.maxScrollExtent) {
        p.jumpTo(p.maxScrollExtent);
      }
      attempts++;
      if (attempts < 4 && _scroll.hasClients && _scroll.position.pixels < _scroll.position.maxScrollExtent - 0.5) {
        WidgetsBinding.instance.addPostFrameCallback(step);
      } else {
        _followScheduled = false;
        _saveSnapshot();
      }
    }

    WidgetsBinding.instance.addPostFrameCallback(step);
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _resumeFollow() {
    if (!_followWaiting || _userHasList) return;
    _followWaiting = false;
    if (!_pinned) return;
    _held = false;
    _follow();
  }

  void _onFingerUp() {
    if (_fingers > 0) _fingers--;
    _resumeFollow();
  }

  void _jumpToBottom() {
    _pinned = true;
    _goingUp = false;
    _held = false;
    _followWaiting = false;
    _followNow = true;
    _hasNew.value = false;
    _showJump.value = false;
    _follow();
    _saveSnapshot();
  }

  void _consumeScrollMetrics(ScrollMetrics metrics, void Function(ScrollMetrics) consume) {
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      final position = _scroll.hasClients ? _scroll.position : null;
      _afterFrame(() {
        if (_scroll.hasClients && identical(_scroll.position, position)) {
          consume(_scroll.position);
        }
      });
    } else {
      consume(metrics);
    }
  }

  bool _onMetrics(ScrollMetricsNotification n) {
    if (n.depth != 0) return false;
    _consumeScrollMetrics(n.metrics, _applyMetrics);
    return false;
  }

  void _applyMetrics(ScrollMetrics metrics) {
    if (_held && _pinned && !_atBottom()) {
      _pinned = false;
      if (!_showJump.value && !_atBottom(160)) _showJump.value = true;
    }
    _saveSnapshot();
  }

  bool _onScroll(ScrollNotification n) {
    if (n.depth != 0) return false;
    _consumeScrollMetrics(n.metrics, (metrics) => _applyScroll(n, metrics));
    return false;
  }

  void _applyScroll(ScrollNotification n, ScrollMetrics metrics) {
    if (n is UserScrollNotification) _held = false;
    if (n is UserScrollNotification && n.direction == ScrollDirection.forward) {
      if (_followWaiting) {
        _hasNew.value = true;
        _followWaiting = false;
      }
      _pinned = false;
      _goingUp = true;
    } else if (n is UserScrollNotification && n.direction == ScrollDirection.reverse) {
      _goingUp = false;
    } else if (n is ScrollEndNotification) {
      _goingUp = false;
      if (!_followWaiting || !_pinned) _pinned = _atBottom();
      scheduleMicrotask(() {
        if (mounted) _resumeFollow();
      });
    } else if (n is ScrollUpdateNotification && !_goingUp && !_followWaiting) {
      _pinned = _atBottom();
    }

    final atBottom = _atBottom(24);
    if (atBottom && !_goingUp && !_followWaiting) {
      _pinned = true;
    }
    final showJump = !_atBottom(_showJump.value ? 24 : 160) || (!_pinned && _hasNew.value && !atBottom);
    if (_showJump.value != showJump) _showJump.value = showJump;
    if (atBottom && !_goingUp) {
      _hasNew.value = false;
    }
    _saveSnapshot();
  }

  Widget _buildItem(int index) {
    final item = _items[index];
    return Padding(
      key: ValueKey<String>('${widget.itemKeyPrefix}${item.id}'),
      padding: EdgeInsets.only(
        left: widget.padding.left,
        right: widget.padding.right,
        bottom: 10,
      ),
      child: ProviderTranscriptItemView(
        spec: widget.spec,
        agent: widget.agent,
        item: item,
        stepNumber: index + 1,
        isLast: index == _items.length - 1,
        errorFallbackLabel: widget.errorFallbackLabel,
        streamFallbackLabel: widget.streamFallbackLabel,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final split = _split;
    return LayoutBuilder(
      builder: (context, constraints) {
        final viewport = constraints.maxHeight;
        if (_lastViewportHeight != null && _lastViewportHeight != viewport) {
          if (_pinned) {
            _follow();
          } else if (_scroll.hasClients && _scroll.position.hasContentDimensions) {
            final shift = viewport - _lastViewportHeight!;
            if (shift != 0) _scroll.position.correctBy(shift);
          }
        }
        _lastViewportHeight = viewport;
        _viewportHeight = viewport;

        return Stack(
          children: [
            Listener(
              onPointerDown: (_) {
                _fingers++;
                _held = true;
              },
              onPointerUp: (_) => _onFingerUp(),
              onPointerCancel: (_) => _onFingerUp(),
              child: NotificationListener<ScrollMetricsNotification>(
                onNotification: _onMetrics,
                child: NotificationListener<ScrollNotification>(
                  onNotification: _onScroll,
                  child: CustomScrollView(
                    key: widget.listKey,
                    controller: _scroll,
                    physics: _physics,
                    scrollBehavior: ScrollConfiguration.of(context).copyWith(overscroll: false),
                    center: _centerKey,
                    anchor: 1.0,
                    slivers: [
                      SliverToBoxAdapter(
                        key: _topPaddingKey,
                        child: SizedBox(height: widget.padding.top),
                      ),
                      SliverList(
                        key: _beforeKey,
                        delegate: SliverChildBuilderDelegate(
                          (context, i) => _buildItem(split - 1 - i),
                          childCount: split,
                          findChildIndexCallback: (key) {
                            final idx = _indexForItemKey(key);
                            return idx == null || idx >= split ? null : split - 1 - idx;
                          },
                        ),
                      ),
                      SliverList(
                        key: _centerKey,
                        delegate: SliverChildBuilderDelegate(
                          (context, i) => _buildItem(split + i),
                          childCount: _items.length - split,
                          findChildIndexCallback: (key) {
                            final idx = _indexForItemKey(key);
                            return idx == null || idx < split ? null : idx - split;
                          },
                        ),
                      ),
                      if (widget.footer != null)
                        SliverToBoxAdapter(
                          child: Padding(
                            padding: EdgeInsets.only(left: widget.padding.left, right: widget.padding.right),
                            child: widget.footer,
                          ),
                        ),
                      SliverToBoxAdapter(
                        child: SizedBox(height: widget.padding.bottom),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            Positioned(
              right: math.max(0.0, (constraints.maxWidth - AppSpace.readingWidth) / 2) + AppSpace.floatInset,
              bottom: 12,
              child: _ProviderJumpToBottom(
                visible: _showJump,
                hasNew: _hasNew,
                onTap: _jumpToBottom,
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Visibility-animated wrapper around the shared native [JumpToBottomCircle]
/// control.
class _ProviderJumpToBottom extends StatelessWidget {
  const _ProviderJumpToBottom({
    required this.visible,
    required this.hasNew,
    required this.onTap,
  });

  final ValueListenable<bool> visible;
  final ValueListenable<bool> hasNew;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final quick = AppMotion.of(context, AppMotion.quick);

    return ValueListenableBuilder<bool>(
      valueListenable: visible,
      builder: (context, show, _) => AnimatedSwitcher(
        duration: quick,
        transitionBuilder: (child, animation) => FadeTransition(
          opacity: animation,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.8, end: 1.0).animate(animation),
            child: child,
          ),
        ),
        child: show
            ? Semantics(
                key: ProviderTranscriptListView.jumpToBottomKey,
                button: true,
                label: l10n.chatBackToBottom,
                excludeSemantics: true,
                onTap: onTap,
                child: JumpToBottomCircle(
                  hasNew: hasNew,
                  onTap: onTap,
                  newOutputKey: ProviderTranscriptListView.newOutputIndicatorKey,
                ),
              )
            : const SizedBox.shrink(key: ValueKey<String>('provider-transcript-jump-hidden')),
      ),
    );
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
  bool _initialized = false;
  ProviderTranscriptScopeKey? _loadedScope;

  String get _memoryKey => 'reasoning:${widget.item.id}';
  Object get _storageId => ('provider-transcript-reasoning-expanded', widget.item.id);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = ProviderTranscriptScope.maybeOf(context)?.scope;
    if (!_initialized || _loadedScope != scope) {
      _initialized = true;
      _loadedScope = scope;
      _loadExpanded();
    }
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
    final transcriptScope = ProviderTranscriptScope.maybeOf(context);
    if (transcriptScope != null) {
      _expanded = transcriptScope.memory.itemExpanded(transcriptScope.scope, _memoryKey) ?? false;
      return;
    }
    final saved = PageStorage.maybeOf(context)?.readState(context, identifier: _storageId);
    _expanded = saved is bool ? saved : false;
  }

  void _toggle() {
    final next = !_expanded;
    final transcriptScope = ProviderTranscriptScope.maybeOf(context);
    if (transcriptScope != null) {
      transcriptScope.memory.setItemExpanded(transcriptScope.scope, _memoryKey, next);
    } else {
      PageStorage.maybeOf(context)?.writeState(context, next, identifier: _storageId);
    }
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

    final header = LayoutBuilder(
      builder: (context, constraints) {
        final maxLabelWidth = constraints.hasBoundedWidth
            ? (constraints.maxWidth * 0.45).clamp(56.0, 140.0)
            : 140.0;
        return Row(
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
                constraints: BoxConstraints(maxWidth: maxLabelWidth),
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
      },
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

String _oneLineSummary(String raw) {
  for (final line in raw.split(RegExp(r'\r?\n'))) {
    final trimmed = line.trim();
    if (trimmed.isNotEmpty) {
      return trimmed.replaceAll(RegExp(r'\s+'), ' ');
    }
  }
  return '';
}

bool _isToolResultError(CollaborationItem item) {
  final title = item.title.trim().toLowerCase();
  if (title == 'error' || title == 'failed' || title.startsWith('error:') || title.startsWith('failed:')) {
    return true;
  }
  final text = item.text.trim().toLowerCase();
  return text == 'failed' ||
      text == 'error' ||
      text.startsWith('failed:') ||
      text.startsWith('error:') ||
      (text.startsWith('failed ') && text.length <= 80);
}

class _TranscriptCollapsibleDetailRow extends StatefulWidget {
  const _TranscriptCollapsibleDetailRow({
    required this.itemId,
    required this.memoryNamespace,
    required this.toggleKey,
    required this.bodyKey,
    required this.leading,
    required this.label,
    required this.detail,
    this.monoLabel = false,
    this.isError = false,
  });

  final String itemId;
  final String memoryNamespace;
  final Key toggleKey;
  final Key bodyKey;
  final Widget leading;
  final String label;
  final String detail;
  final bool monoLabel;
  final bool isError;

  @override
  State<_TranscriptCollapsibleDetailRow> createState() => _TranscriptCollapsibleDetailRowState();
}

class _TranscriptCollapsibleDetailRowState extends State<_TranscriptCollapsibleDetailRow> {
  bool _expanded = false;
  Widget? _body;
  bool _initialized = false;
  ProviderTranscriptScopeKey? _loadedScope;

  String get _memoryKey => '${widget.memoryNamespace}:${widget.itemId}';
  Object get _storageId => ('provider-transcript-${widget.memoryNamespace}-expanded', widget.itemId);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = ProviderTranscriptScope.maybeOf(context)?.scope;
    if (!_initialized || _loadedScope != scope) {
      _initialized = true;
      _loadedScope = scope;
      _loadExpanded();
    }
  }

  @override
  void didUpdateWidget(_TranscriptCollapsibleDetailRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.itemId != widget.itemId || oldWidget.memoryNamespace != widget.memoryNamespace) {
      _loadExpanded();
      _body = null;
    }
  }

  void _loadExpanded() {
    final transcriptScope = ProviderTranscriptScope.maybeOf(context);
    if (transcriptScope != null) {
      _expanded = transcriptScope.memory.itemExpanded(transcriptScope.scope, _memoryKey) ?? false;
      return;
    }
    final saved = PageStorage.maybeOf(context)?.readState(context, identifier: _storageId);
    _expanded = saved is bool ? saved : false;
  }

  void _toggle() {
    final next = !_expanded;
    final transcriptScope = ProviderTranscriptScope.maybeOf(context);
    if (transcriptScope != null) {
      transcriptScope.memory.setItemExpanded(transcriptScope.scope, _memoryKey, next);
    } else {
      PageStorage.maybeOf(context)?.writeState(context, next, identifier: _storageId);
    }
    setState(() => _expanded = next);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final dsh = DshColors.of(context);
    final detail = widget.detail.trim();
    final hasDetail = detail.isNotEmpty;
    final preview = hasDetail ? _oneLineSummary(detail) : '';
    final labelStyle = widget.monoLabel
        ? AppType.monoLabel(
            color: widget.isError ? dsh.danger : dsh.codeWellFg,
            weight: FontWeight.w600,
          )
        : StreamRow.label(context)?.copyWith(color: widget.isError ? dsh.danger : null);
    final previewStyle = widget.monoLabel
        ? AppType.mono(size: 12.5, color: widget.isError ? dsh.danger : dsh.textTertiary, height: 1.3)
        : StreamRow.detail(context)?.copyWith(color: widget.isError ? dsh.danger : dsh.textTertiary);

    final header = LayoutBuilder(
      builder: (context, constraints) {
        final maxLabelWidth = constraints.hasBoundedWidth
            ? (constraints.maxWidth * 0.45).clamp(56.0, 148.0)
            : 148.0;
        final labelText = Text(
          widget.label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: labelStyle,
        );
        return Row(
          children: [
            widget.leading,
            const SizedBox(width: StreamRow.gap),
            if (preview.isNotEmpty) ...[
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: maxLabelWidth),
                child: labelText,
              ),
              const StreamDot(),
              Expanded(
                child: Text(
                  preview,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: previewStyle,
                ),
              ),
            ] else
              Expanded(child: labelText),
            if (hasDetail) ...[
              const SizedBox(width: 4),
              StreamChevron(open: _expanded),
            ],
          ],
        );
      },
    );

    if (!hasDetail) {
      return StreamRowFrame(child: header);
    }

    if (_expanded) {
      _body = StreamThread(
        child: Padding(
          key: widget.bodyKey,
          padding: const EdgeInsets.only(top: 4, bottom: 8),
          child: _TranscriptCodeWell(
            title: widget.label,
            text: detail,
            borderColor: widget.isError ? dsh.danger.withValues(alpha: 0.35) : null,
          ),
        ),
      );
    }

    final semanticsLabel = preview.isEmpty ? widget.label : '${widget.label}, $preview';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          key: widget.toggleKey,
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

class _TranscriptToolRow extends StatelessWidget {
  const _TranscriptToolRow({super.key, required this.item});

  final CollaborationItem item;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final toolName = item.title.isEmpty ? l10n.collabTranscriptTool : item.title;
    return _TranscriptCollapsibleDetailRow(
      itemId: item.id,
      memoryNamespace: 'tool',
      toggleKey: ProviderTranscriptItemView.toolToggleKey(item.id),
      bodyKey: ProviderTranscriptItemView.toolBodyKey(item.id),
      leading: ToolGlyph(name: _toolGlyphName(toolName), size: StreamRow.lead),
      label: toolName,
      detail: item.text,
      monoLabel: true,
    );
  }
}

class _TranscriptToolResultRow extends StatelessWidget {
  const _TranscriptToolResultRow({super.key, required this.item});

  final CollaborationItem item;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final dsh = DshColors.of(context);
    final title = item.title.isEmpty ? l10n.collabTranscriptToolResult : item.title;
    final failed = _isToolResultError(item);
    return _TranscriptCollapsibleDetailRow(
      itemId: item.id,
      memoryNamespace: 'tool-result',
      toggleKey: ProviderTranscriptItemView.toolResultToggleKey(item.id),
      bodyKey: ProviderTranscriptItemView.toolResultBodyKey(item.id),
      leading: StreamLead(
        child: Icon(
          failed ? AppIcons.failed : AppIcons.completed,
          size: 15,
          color: failed ? dsh.danger : dsh.success,
        ),
      ),
      label: title,
      detail: item.text,
      isError: failed,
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
