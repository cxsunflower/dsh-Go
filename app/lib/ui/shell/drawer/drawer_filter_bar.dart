// The drawer's status filters (全部 / 运行中 / 待确认 /
// 未读) as quiet capsules, and the list's options key.

import 'package:dsh_client/dsh_client.dart' show SessionSummary;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../state/agent_conversations_state.dart' show agentConversationCatalogProvider;
import '../../../state/drawer_view_state.dart';
import '../../../state/read_list_cache.dart' show ReadListStatus;
import '../../../state/session_attention_state.dart';
import '../../common/capsule_chip.dart';
import '../../common/read_list_status.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import 'agent_drawer_selection.dart';

/// One row of filter capsules, the first one's edge on the drawer's 10 line.
/// Scrolls sideways when a large text size needs it. Hidden while the list is
/// empty (neither native nor visible external rows) and nothing is filtered.
class DrawerFilterBar extends ConsumerWidget {
  const DrawerFilterBar({super.key});

  /// Gap between capsules.
  static const gap = 8.0;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final filter = ref.watch(drawerFilterProvider);
    final scope = ref.watch(drawerScopeProvider);
    // Reuse the drawer's existing catalog gate so legacy/native-only hosts and
    // standalone native tests never trigger extra agent RPCs.
    final hasAgents =
        ref.exists(agentConversationCatalogProvider) &&
        ref.watch(agentConversationCatalogProvider.select((a) => !a.isLoading && !a.hasError && a.value != null));
    final external = hasAgents ? ref.watch(drawerExternalFilterSummaryProvider) : const DrawerExternalFilterSummary();
    final hasNative = scope != null && scope.sessions.isNotEmpty;
    final hasAny = hasNative || external.hasVisibleExternal;
    if ((scope == null && !external.hasVisibleExternal) || (!hasAny && filter == DrawerFilter.all)) {
      return const SizedBox(width: double.infinity);
    }
    final readOnly = scope?.readOnly ?? true;
    final readOnlyStatus = scope?.status ?? ReadListStatus.updating;
    final nativeSessions = scope?.sessions ?? const <SessionSummary>[];
    late final listed = {for (final s in nativeSessions) s.sessionId};
    final nativePending = readOnly
        ? 0
        : ref.watch(pendingInteractionsProvider).keys.where((id) => listed.contains(id)).length;
    final nativeUnread = readOnly ? 0 : ref.watch(unreadSessionIdsProvider).where((id) => listed.contains(id)).length;
    final pending = readOnly ? 0 : nativePending + external.pending;
    final unread = readOnly ? 0 : nativeUnread + external.unread;
    String label(DrawerFilter f) => switch (f) {
      _ when f == filter && readOnly => readListHeading(f.label, readOnlyStatus),
      DrawerFilter.pending when pending > 0 => '${f.label} $pending',
      DrawerFilter.unread when unread > 0 => '${f.label} $unread',
      _ => f.label,
    };
    final theme = Theme.of(context);
    // On the drawer's glass the chips' opaque canvas would hide their faint
    // fill (the capsule clears it only in dark mode).
    return Theme(
      data: theme.copyWith(canvasColor: Colors.transparent),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(10, 2, 10, 4),
        child: Row(
          children: [
            for (final (i, f) in DrawerFilter.values.indexed) ...[
              if (i > 0) const SizedBox(width: gap),
              Semantics(
                label: l10n.shellFilterLabel(label(f)),
                selected: f == filter,
                excludeSemantics: true,
                button: true,
                onTap: () => ref.read(drawerFilterProvider.notifier).set(f),
                child: CapsuleChoiceChip(
                  label: label(f),
                  selected: f == filter,
                  onSelected: () => ref.read(drawerFilterProvider.notifier).set(f),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 「对话列表」 options: a round key at the end of the workspace row, its
/// visible circle ending on the 10 line.
class DrawerViewButton extends StatelessWidget {
  const DrawerViewButton({super.key, required this.onTap});

  final VoidCallback onTap;

  /// Visible circle and tap target (the workspace row's height).
  static const size = 36.0;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Tooltip(
      message: l10n.shellChatList,
      child: Semantics(
        button: true,
        label: l10n.shellChatList,
        onTap: onTap,
        excludeSemantics: true,
        child: Material(
          type: MaterialType.transparency,
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: SizedBox.square(
              dimension: size,
              child: Icon(AppIcons.more, size: 20, color: DshColors.of(context).textTertiary),
            ),
          ),
        ),
      ),
    );
  }
}
