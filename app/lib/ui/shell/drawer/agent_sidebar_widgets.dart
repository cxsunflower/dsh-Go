// Shared visual primitives, status helpers, directory formatters, and
// per-host sidebar mode / external-unread tracking for the mixed-agent drawer.

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../state/agent_conversations_state.dart' show isPlaceholderAgentConversationTitle;
import '../../../state/hosts_state.dart';
import '../../../state/read_list_identity.dart';
import '../../../state/session_search.dart' show folderLabel;
import '../../agents/agent_brand_mark.dart';
import '../../agents/provider_theme.dart';
import '../../common/segmented_pill.dart';
import '../../common/status_dot.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';

// ── Sidebar mode (Open vs History) ───────────────────────────────────────────

enum AgentSidebarMode { open, history }

class AgentSidebarModeController extends Notifier<AgentSidebarMode> {
  @override
  AgentSidebarMode build() {
    ref.watch(activeHostProvider);
    return AgentSidebarMode.open;
  }

  void set(AgentSidebarMode mode) {
    if (state != mode) state = mode;
  }
}

final agentSidebarModeProvider = NotifierProvider<AgentSidebarModeController, AgentSidebarMode>(
  AgentSidebarModeController.new,
);

/// Compact DSH-styled Open / History switcher shown in the drawer when the
/// active host exposes the multi-agent conversation catalog.
class AgentSidebarModeBar extends ConsumerWidget {
  const AgentSidebarModeBar({super.key});

  static const barKey = ValueKey<String>('agent-sidebar-mode-bar');

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final mode = ref.watch(agentSidebarModeProvider);
    return Padding(
      key: barKey,
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 4),
      child: SegmentedPill<AgentSidebarMode>(
        segments: [
          PillSegment(AgentSidebarMode.open, l10n.agentSidebarTabOpen),
          PillSegment(AgentSidebarMode.history, l10n.agentSidebarTabHistory),
        ],
        selected: mode,
        onChanged: (next) => ref.read(agentSidebarModeProvider.notifier).set(next),
      ),
    );
  }
}

// ── External conversation unread tracking (per host) ─────────────────────────

@immutable
class AgentSeenState {
  const AgentSeenState({this.seenAt = const {}, this.unread = const {}});

  final Map<String, DateTime> seenAt;
  final Set<String> unread;
}

/// Tracks unread activity for external agent conversations on the active host.
///
/// Keyed by opaque conversation id, automatically cleared on host switch.
/// First observation records the baseline timestamp; subsequent updates while
/// the conversation is not active mark it unread until opened or activated.
class AgentSidebarSeenController extends Notifier<AgentSeenState> {
  @override
  AgentSeenState build() {
    ref.watch(activeHostProvider);
    ref.watch(readListIdentityProvider);
    return const AgentSeenState();
  }

  void observe(Iterable<AgentConversation> rows, {String? activeConversationId}) {
    var changed = false;
    final seenAt = Map<String, DateTime>.of(state.seenAt);
    final unread = Set<String>.of(state.unread);

    for (final row in rows) {
      final id = row.id;
      if (id == activeConversationId) {
        if (seenAt[id] != row.updatedAt || unread.contains(id)) {
          seenAt[id] = row.updatedAt;
          unread.remove(id);
          changed = true;
        }
        continue;
      }
      final prev = seenAt[id];
      if (prev == null) {
        seenAt[id] = row.updatedAt;
        changed = true;
      } else if (row.updatedAt.isAfter(prev)) {
        if (unread.add(id)) changed = true;
      }
    }

    if (changed) {
      state = AgentSeenState(seenAt: seenAt, unread: unread);
    }
  }

  void markSeen(String conversationId, DateTime updatedAt) {
    final prev = state.seenAt[conversationId];
    if (prev == updatedAt && !state.unread.contains(conversationId)) return;
    final seenAt = Map<String, DateTime>.of(state.seenAt)..[conversationId] = updatedAt;
    final unread = Set<String>.of(state.unread)..remove(conversationId);
    state = AgentSeenState(seenAt: seenAt, unread: unread);
  }
}

final agentSidebarSeenProvider = NotifierProvider<AgentSidebarSeenController, AgentSeenState>(
  AgentSidebarSeenController.new,
);

// ── Status & naming helpers ──────────────────────────────────────────────────

bool isDshAgentId(String agentId) => CollaborationAgent.tryParse(agentId) == CollaborationAgent.dsh;

bool isAgentConversationRunning(String status) {
  final norm = status.trim().toLowerCase();
  return norm == 'running' || norm == 'busy' || norm == 'starting' || norm == 'in_progress' || norm == 'active';
}

bool isAgentConversationPending(String status) {
  final norm = status.trim().toLowerCase();
  return norm == 'waiting' || norm == 'pending' || norm == 'needs_input' || norm == 'approval' || norm == 'blocked';
}

bool isAgentConversationOpenStatus(String status) {
  final norm = status.trim().toLowerCase();
  return isAgentConversationRunning(norm) || isAgentConversationPending(norm) || norm == 'open' || norm == 'live';
}

StatusTone agentConversationStatusTone(String status) {
  final norm = status.trim().toLowerCase();
  if (isAgentConversationRunning(norm)) return StatusTone.busy;
  if (isAgentConversationPending(norm)) return StatusTone.warn;
  return switch (norm) {
    'completed' || 'done' || 'ok' || 'succeeded' => StatusTone.ok,
    'failed' || 'error' || 'crashed' => StatusTone.error,
    _ => StatusTone.idle,
  };
}

String agentConversationStatusLabel(String status, L10n l10n) {
  final norm = status.trim().toLowerCase();
  if (isAgentConversationRunning(norm)) return l10n.agentSidebarStatusRunning;
  if (isAgentConversationPending(norm)) return l10n.agentSidebarStatusWaiting;
  return switch (norm) {
    'completed' || 'done' || 'ok' || 'succeeded' => l10n.agentSidebarStatusCompleted,
    'failed' || 'error' || 'crashed' => l10n.agentSidebarStatusFailed,
    'stopped' || 'cancelled' || 'canceled' || 'closed' || 'ended' => l10n.agentSidebarStatusStopped,
    'idle' || '' => l10n.agentSidebarStatusIdle,
    _ => status,
  };
}

/// Extracts a bounded, single-line snippet from an unsent [draft], or null when
/// [draft] is null, empty, or whitespace-only.
String? agentDraftSnippet(String? draft, {int maxChars = 120}) {
  if (draft == null || maxChars <= 0) return null;
  for (final line in draft.split(RegExp(r'\r?\n'))) {
    final clean = line.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (clean.isEmpty) continue;
    final chars = clean.characters;
    final bounded = chars.length <= maxChars ? clean : chars.take(maxChars).toString().trimRight();
    if (bounded.isNotEmpty) return bounded;
  }
  return null;
}

String agentConversationDisplayTitle({
  required String agent,
  AgentConversation? conversation,
  String? titleOverride,
  String? dshSessionTitle,
  String? displayName,
  String? draft,
  required L10n l10n,
}) {
  final custom = conversation?.customTitle?.trim();
  if (custom != null && custom.isNotEmpty) return custom;
  final override = titleOverride?.trim();
  if (override != null && !isPlaceholderAgentConversationTitle(override, agent)) return override;
  final convTitle = conversation?.title.trim();
  if (convTitle != null && !isPlaceholderAgentConversationTitle(convTitle, agent)) return convTitle;
  final nativeTitle = dshSessionTitle?.trim();
  if (nativeTitle != null && nativeTitle.isNotEmpty) return nativeTitle;
  if (conversation == null) {
    final customName = displayName?.trim();
    if (customName != null && customName.isNotEmpty) return customName;
    final snippet = agentDraftSnippet(draft);
    if (snippet != null) return snippet;
    return isDshAgentId(agent) ? l10n.commonNewChat : '${agentDisplayName(agent, l10n)} · ${l10n.agentSidebarDraftBadge}';
  }
  return l10n.agentSidebarUntitled;
}

String normalizeConversationDir(String cwd) {
  final trimmed = cwd.trim();
  if (trimmed.isEmpty) return '';
  if (trimmed == '/' || trimmed == '\\') return trimmed;
  return trimmed.replaceAll(RegExp(r'[/\\]+$'), '');
}

String conversationDirTitle(String cwd, {Map<String, String> workspaceTitlesByPath = const {}, required L10n l10n}) {
  final norm = normalizeConversationDir(cwd);
  if (norm.isEmpty) return l10n.agentSidebarHistoryUnknownDir;
  final known = workspaceTitlesByPath[norm];
  if (known != null && known.isNotEmpty) return known;
  return folderLabel(norm) ?? norm;
}

String shortNativeId(String nativeId) {
  final trimmed = nativeId.trim();
  if (trimmed.length <= 12) return trimmed;
  return '${trimmed.substring(0, 8)}…${trimmed.substring(trimmed.length - 4)}';
}

String formatConversationTime(DateTime timestamp, DateTime now, L10n l10n) {
  final local = timestamp.toLocal();
  final localNow = now.toLocal();
  final today = DateTime(localNow.year, localNow.month, localNow.day);
  final day = DateTime(local.year, local.month, local.day);
  final diff = today.difference(day).inDays;
  final hh = local.hour.toString().padLeft(2, '0');
  final mm = local.minute.toString().padLeft(2, '0');
  if (diff <= 0) return '$hh:$mm';
  if (diff == 1) return l10n.commonYesterday;
  if (local.year == localNow.year) return '${local.month}/${local.day}';
  return '${local.year}/${local.month}/${local.day}';
}

// ── Per-agent provider mark ──────────────────────────────────────────────────

/// Compact provider mark for sidebar rows, history entries, and active tabs.
/// Delegates to the shared offline [AgentBrandMark] (DSH [BrandMark], bundled
/// first-party logos for external providers, distinguishing neutral initials
/// for unknown host ids).
class AgentProviderMark extends StatelessWidget {
  const AgentProviderMark({
    super.key,
    required this.agentId,
    this.size = 20,
    this.semanticLabel,
  });

  final String agentId;
  final double size;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) => AgentBrandMark(
    agentId: agentId,
    size: size,
    semanticLabel: semanticLabel,
  );
}

/// Compact surface indicator (CLI icon) when a conversation tab is in raw CLI mode.
class AgentSurfaceBadge extends StatelessWidget {
  const AgentSurfaceBadge({super.key, required this.surface});

  final String surface;

  @override
  Widget build(BuildContext context) {
    if (surface != 'cli') return const SizedBox.shrink();
    final colors = DshColors.of(context);
    return Tooltip(
      message: context.l10n.agentSidebarSurfaceCli,
      child: Icon(AppIcons.terminal, size: 13, color: colors.textTertiary),
    );
  }
}
