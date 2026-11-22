// Permission-light GitHub Issue/PR workspace reference surface + honest
// connected-host entry point.
//
// * Strictly validates only `https://github.com/<owner>/<repo>/(issues|pull)/<number>`.
// * Never requests new GitHub OAuth scopes and never fabricates issue/PR data.
// * Stores validated workspace references strictly under a verified host
//   identity (`verifiedHostPreferenceIdentityProvider`, never falling back to
//   unverified host IDs) with serialized read-modify-write persistence.
// * Fences add/remove prompts, action sheets, workspace picker, and agent
//   chooser launches against host/identity changes so old-host drafts,
//   clipboard writes, or provider traffic never leak across hosts.

import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart' hide SettingsSection;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../l10n/l10n.dart';
import '../../state/agent_conversations_state.dart';
import '../../state/connection_state.dart';
import '../../state/hosts_state.dart' show HostRef, activeHostProvider;
import '../../state/read_list_identity.dart' show ReadListIdentity, verifiedHostPreferenceIdentityProvider;
import '../../state/workspaces_state.dart';
import '../agents/agent_cli_setup_sheet.dart' show openSafeExternalUrl;
import '../agents/agent_launch_sheet.dart';
import '../agents/agent_ui_preferences.dart';
import '../agents/collaboration_sheets.dart' show showLeadGoalSheet;
import '../common/app_sheet.dart';
import '../common/list_page_row.dart';
import '../common/sheet_title_bar.dart';
import '../common/status_chip.dart';
import '../features/feature_widgets.dart' show FeatureOffline;
import '../remote/remote_screen.dart';
import '../settings/settings_widgets.dart' show SettingsSection;
import '../shell/page_frame.dart';
import '../terminal/terminal_page.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'text_prompt.dart';
import 'workspace_format.dart';

/// Strictly validated `https://github.com/<owner>/<repo>/(issues|pull)/<number>` reference.
@immutable
class GitHubWorkspaceRef {
  const GitHubWorkspaceRef({
    required this.owner,
    required this.repo,
    required this.kind,
    required this.number,
  });

  final String owner;
  final String repo;

  /// `'issues'` or `'pull'`.
  final String kind;
  final int number;

  bool get isPullRequest => kind == 'pull';
  String get repoSlug => '$owner/$repo';
  String get canonicalUrl => 'https://github.com/$owner/$repo/$kind/$number';
  String get label => '$owner/$repo#$number';

  static final _pattern = RegExp(
    r'^https://github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/(issues|pull)/([1-9][0-9]*)/?$',
  );

  /// Parses strictly `https://github.com/<owner>/<repo>/(issues|pull)/<number>`.
  /// Returns null for any other scheme, host, path, query, or fragment.
  static GitHubWorkspaceRef? tryParse(String raw) {
    final trimmed = raw.trim();
    final match = _pattern.firstMatch(trimmed);
    if (match == null) return null;
    final owner = match.group(1)!;
    final repo = match.group(2)!;
    if (owner == '.' || owner == '..' || repo == '.' || repo == '..') return null;
    final number = int.tryParse(match.group(4)!);
    if (number == null || number <= 0) return null;
    return GitHubWorkspaceRef(
      owner: owner,
      repo: repo,
      kind: match.group(3)!,
      number: number,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is GitHubWorkspaceRef &&
      owner == other.owner &&
      repo == other.repo &&
      kind == other.kind &&
      number == other.number;

  @override
  int get hashCode => Object.hash(owner, repo, kind, number);
}

String _refsStorageKeyFor(ReadListIdentity identity) => 'githubWorkspaceRefs.v1.${identity.digest}';

/// Storage key strictly scoped to a verified host preference identity.
/// Returns `null` when host identity is unverified (never falls back to host id).
final _refsStorageKeyProvider = Provider<String?>((ref) {
  final identity = ref.watch(verifiedHostPreferenceIdentityProvider);
  return identity == null ? null : _refsStorageKeyFor(identity);
});

final _pendingRefOps = <String, Future<void>>{};

Future<T> _inOrder<T>(String key, Future<T> Function() run) async {
  final prior = _pendingRefOps[key];
  final done = Completer<void>();
  _pendingRefOps[key] = done.future;
  try {
    if (prior != null) await prior;
    return await run();
  } finally {
    if (_pendingRefOps[key] == done.future) _pendingRefOps.remove(key);
    done.complete();
  }
}

Future<Map<String, List<GitHubWorkspaceRef>>> _readStoredRefs(String key) async {
  try {
    final raw = await SharedPreferencesAsync().getString(key);
    if (raw == null || raw.isEmpty) return const {};
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return const {};
    final parsed = <String, List<GitHubWorkspaceRef>>{};
    for (final entry in decoded.entries) {
      if (entry.key is! String || entry.value is! List) continue;
      final refs = <GitHubWorkspaceRef>[];
      for (final item in entry.value as List) {
        if (item is String) {
          final refItem = GitHubWorkspaceRef.tryParse(item);
          if (refItem != null && !refs.contains(refItem)) refs.add(refItem);
        }
      }
      if (refs.isNotEmpty) parsed[entry.key as String] = List.unmodifiable(refs);
    }
    return Map.unmodifiable(parsed);
  } catch (_) {
    return const {};
  }
}

Future<void> _writeStoredRefs(String key, Map<String, List<GitHubWorkspaceRef>> next) async {
  try {
    final json = {
      for (final entry in next.entries)
        if (entry.value.isNotEmpty) entry.key: [for (final r in entry.value) r.canonicalUrl],
    };
    await SharedPreferencesAsync().setString(key, jsonEncode(json));
  } catch (_) {
    // Keep in-memory state.
  }
}

class _GitHubWorkspaceRefsController extends Notifier<Map<String, List<GitHubWorkspaceRef>>> {
  String? _loadedKey;
  int _generation = 0;

  @override
  Map<String, List<GitHubWorkspaceRef>> build() {
    final key = ref.watch(_refsStorageKeyProvider);
    final gen = ++_generation;
    _loadedKey = key;
    if (key == null) return const {};
    unawaited(_hydrate(key, gen));
    return const {};
  }

  Future<void> _hydrate(String key, int gen) async {
    final loaded = await _inOrder(key, () => _readStoredRefs(key));
    if (!ref.mounted || _generation != gen || _loadedKey != key || ref.read(_refsStorageKeyProvider) != key) return;
    state = loaded;
  }

  Future<bool> _mutate({
    required ReadListIdentity expectedIdentity,
    required Map<String, List<GitHubWorkspaceRef>>? Function(Map<String, List<GitHubWorkspaceRef>> current) apply,
  }) async {
    final owner = ref;
    final activeIdentity = owner.read(verifiedHostPreferenceIdentityProvider);
    if (activeIdentity == null || activeIdentity != expectedIdentity) return false;
    final key = _refsStorageKeyFor(expectedIdentity);
    final gen = _generation;

    return _inOrder(key, () async {
      if (!owner.mounted || owner.read(verifiedHostPreferenceIdentityProvider) != expectedIdentity) return false;
      final current = await _readStoredRefs(key);
      if (!owner.mounted || owner.read(verifiedHostPreferenceIdentityProvider) != expectedIdentity) return false;
      final next = apply(current);
      if (next == null) {
        if (owner.mounted && _generation == gen && _loadedKey == key && owner.read(_refsStorageKeyProvider) == key) {
          state = current;
        }
        return false;
      }
      final immutable = Map<String, List<GitHubWorkspaceRef>>.unmodifiable(next);
      await _writeStoredRefs(key, immutable);
      if (owner.mounted && _generation == gen && _loadedKey == key && owner.read(_refsStorageKeyProvider) == key) {
        state = immutable;
      }
      return true;
    });
  }

  Future<bool> add(
    String workspaceKey,
    GitHubWorkspaceRef item, {
    required ReadListIdentity expectedIdentity,
  }) => _mutate(
    expectedIdentity: expectedIdentity,
    apply: (current) {
      final existing = current[workspaceKey] ?? const <GitHubWorkspaceRef>[];
      if (existing.contains(item)) return null;
      return Map<String, List<GitHubWorkspaceRef>>.of(current)
        ..[workspaceKey] = List.unmodifiable([item, ...existing]);
    },
  );

  Future<bool> remove(
    String workspaceKey,
    GitHubWorkspaceRef item, {
    required ReadListIdentity expectedIdentity,
  }) => _mutate(
    expectedIdentity: expectedIdentity,
    apply: (current) {
      final existing = current[workspaceKey];
      if (existing == null || !existing.contains(item)) return null;
      final updated = [
        for (final r in existing)
          if (r != item) r,
      ];
      final next = Map<String, List<GitHubWorkspaceRef>>.of(current);
      if (updated.isEmpty) {
        next.remove(workspaceKey);
      } else {
        next[workspaceKey] = List.unmodifiable(updated);
      }
      return next;
    },
  );
}

final githubWorkspaceRefsProvider =
    NotifierProvider<_GitHubWorkspaceRefsController, Map<String, List<GitHubWorkspaceRef>>>(
      _GitHubWorkspaceRefsController.new,
    );

class GitHubWorkPage extends ConsumerStatefulWidget {
  const GitHubWorkPage({super.key, this.initialWorkspace, this.leadSessionId});

  final Workspace? initialWorkspace;
  final String? leadSessionId;

  static const pageKey = ValueKey<String>('github-work-page');
  static const addRefButtonKey = ValueKey<String>('github-work-add-ref');
  static const startAgentKey = ValueKey<String>('github-work-start-agent');
  static const openTerminalKey = ValueKey<String>('github-work-open-terminal');
  static const switchHostKey = ValueKey<String>('github-work-switch-host');
  static Key refRowKey(String url) => ValueKey<String>('github-work-ref-$url');

  @override
  ConsumerState<GitHubWorkPage> createState() => _GitHubWorkPageState();
}

class _GitHubWorkPageState extends ConsumerState<GitHubWorkPage> {
  String? _selectedWorkspaceId;
  late final HostRef _ownerHost;
  bool _hostRetired = false;

  @override
  void initState() {
    super.initState();
    _ownerHost = ref.read(activeHostProvider);
    _selectedWorkspaceId = widget.initialWorkspace?.workspaceId;
    ref.listenManual(activeHostProvider, (prev, next) {
      if (prev != next) {
        if (next != _ownerHost) _hostRetired = true;
        if (_selectedWorkspaceId != null && mounted) {
          setState(() => _selectedWorkspaceId = null);
        }
      }
    });
    ref.listenManual(verifiedHostPreferenceIdentityProvider, (prev, next) {
      if (prev != next && _selectedWorkspaceId != null && mounted) {
        setState(() => _selectedWorkspaceId = null);
      }
    });
  }

  String? get _scopedLeadSessionId =>
      !_hostRetired && ref.read(activeHostProvider) == _ownerHost ? widget.leadSessionId : null;

  bool _sameOwnerRead(HostRef ownerHost, ReadListIdentity? ownerIdentity) =>
      ref.read(activeHostProvider) == ownerHost &&
      ref.read(verifiedHostPreferenceIdentityProvider) == ownerIdentity;

  Workspace? _resolveWorkspace(List<Workspace> workspaces, {required Workspace? initialWorkspace}) {
    final explicitId = _selectedWorkspaceId ?? ref.read(selectedWorkspaceProvider)?.workspaceId;
    if (explicitId != null) {
      for (final w in workspaces) {
        if (w.workspaceId == explicitId) return w;
      }
    }
    return initialWorkspace ?? workspaces.firstOrNull;
  }

  Future<void> _addRef(
    String workspaceKey, {
    required HostRef ownerHost,
    required ReadListIdentity? ownerIdentity,
  }) async {
    if (ownerIdentity == null || !_sameOwnerRead(ownerHost, ownerIdentity)) return;
    final raw = await showTextPrompt(
      context,
      title: context.l10n.githubWorkTitle,
      hint: 'https://github.com/owner/repo/issues/123',
      confirm: context.l10n.commonAdd,
      maxLength: 240,
      validate: (value) => GitHubWorkspaceRef.tryParse(value) == null
          ? 'https://github.com/<owner>/<repo>/(issues|pull)/<number>'
          : null,
    );
    if (raw == null || !mounted || !_sameOwnerRead(ownerHost, ownerIdentity)) return;
    final parsed = GitHubWorkspaceRef.tryParse(raw);
    if (parsed == null) return;
    await ref.read(githubWorkspaceRefsProvider.notifier).add(
      workspaceKey,
      parsed,
      expectedIdentity: ownerIdentity,
    );
  }

  Future<void> _openRefActions(
    String workspaceKey,
    GitHubWorkspaceRef item,
    Workspace? workspace, {
    required HostRef ownerHost,
    required ReadListIdentity? ownerIdentity,
  }) async {
    if (ownerIdentity == null || !_sameOwnerRead(ownerHost, ownerIdentity)) return;
    final l10n = context.l10n;
    final leadId = _scopedLeadSessionId ?? ref.read(visibleNativeSessionProvider);
    final action = await showAppSheet<String>(
      context,
      builder: (sheet) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetTitleBar(item.label, leading: Icon(item.isPullRequest ? AppIcons.fork : AppIcons.bug, size: 20)),
            SheetGroup(
              children: [
                ListPageRow(
                  icon: AppIcons.openExternal,
                  title: l10n.githubWorkOpenInBrowser,
                  subtitle: item.canonicalUrl,
                  chevron: false,
                  onTap: () => Navigator.of(sheet).pop('browser'),
                ),
                ListPageRow(
                  icon: AppIcons.play,
                  title: l10n.githubWorkDispatchAgent,
                  chevron: false,
                  onTap: () => Navigator.of(sheet).pop('dispatch'),
                ),
                if (leadId != null)
                  ListPageRow(
                    icon: AppIcons.team,
                    title: l10n.githubWorkSendToLead,
                    chevron: false,
                    onTap: () => Navigator.of(sheet).pop('lead'),
                  ),
                ListPageRow(
                  icon: AppIcons.delete,
                  title: l10n.commonDelete,
                  danger: true,
                  chevron: false,
                  onTap: () => Navigator.of(sheet).pop('remove'),
                ),
              ],
            ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
    if (!mounted || action == null || !_sameOwnerRead(ownerHost, ownerIdentity)) return;

    switch (action) {
      case 'browser':
        await openSafeExternalUrl(context, ref, Uri.parse(item.canonicalUrl));
      case 'dispatch':
        final kind = item.isPullRequest ? 'PR' : 'Issue';
        final prompt = 'Please inspect GitHub $kind ${item.label}: ${item.canonicalUrl}';
        final picked = await showAgentLaunchSheet(
          context,
          workspace: workspace,
          initialDraft: prompt,
        );
        if (picked != null && mounted && _sameOwnerRead(ownerHost, ownerIdentity)) {
          Navigator.of(context).popUntil((route) => route.isFirst);
        }
      case 'lead':
        final liveLeadId = _scopedLeadSessionId ?? ref.read(visibleNativeSessionProvider);
        if (liveLeadId == null || liveLeadId != leadId) return;
        final catalogAsync = ref.read(agentConversationCatalogProvider);
        final prefs = ref.read(agentUiPreferencesProvider);
        final agents = catalogAsync.isLoading || catalogAsync.hasError || catalogAsync.value == null
            ? const ['dsh']
            : [
                for (final a in catalogAsync.value!)
                  if (isDshAgentId(a.id) || (a.installed && (a.chat || a.cli) && prefs.isEnabled(a.id, agent: a))) a.id,
              ];
        await showLeadGoalSheet(
          context,
          leadId: liveLeadId,
          availableAgents: agents.isEmpty ? const ['dsh'] : agents,
        );
      case 'remove':
        await ref.read(githubWorkspaceRefsProvider.notifier).remove(
          workspaceKey,
          item,
          expectedIdentity: ownerIdentity,
        );
    }
  }

  Future<void> _pickWorkspace(
    List<Workspace> workspaces,
    Workspace? active,
    bool local, {
    required HostRef ownerHost,
    required ReadListIdentity? ownerIdentity,
  }) async {
    final l10n = context.l10n;
    final picked = await showAppSheet<String>(
      context,
      builder: (sheet) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetTitleBar(l10n.githubWorkWorkspaceLabel),
            SheetGroup(
              children: [
                for (final w in workspaces)
                  ListPageRow(
                    icon: AppIcons.workspace,
                    title: workspaceTitle(w),
                    subtitle: displayPath(w.path, local: local),
                    chevron: false,
                    trailing: w.workspaceId == active?.workspaceId
                        ? Icon(AppIcons.selected, size: 20, color: Theme.of(sheet).colorScheme.primary)
                        : null,
                    onTap: () => Navigator.of(sheet).pop(w.workspaceId),
                  ),
              ],
            ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
    if (picked != null && mounted && _sameOwnerRead(ownerHost, ownerIdentity)) {
      setState(() => _selectedWorkspaceId = picked);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final currentHost = ref.watch(activeHostProvider);
    final currentIdentity = ref.watch(verifiedHostPreferenceIdentityProvider);
    final connected = ref.watch(activeConnectionProvider).value != null || ref.watch(workspacesProvider).ready;

    if (!connected) {
      return AppPage.list(
        key: GitHubWorkPage.pageKey,
        title: l10n.githubWorkTitle,
        children: const [FeatureOffline()],
      );
    }

    final local = ref.watch(activeConnectionProvider.select((c) => c.value?.isLocal ?? true));
    final workspaces = ref.watch(workspacesProvider.select((s) => s.workspaces));
    final initialWorkspace = !_hostRetired && currentHost == _ownerHost ? widget.initialWorkspace : null;
    final workspace = _resolveWorkspace(workspaces, initialWorkspace: initialWorkspace);
    final workspaceKey = workspace?.workspaceId ?? '__default__';
    final canEditRefs = currentIdentity != null;
    final refs = canEditRefs
        ? (ref.watch(githubWorkspaceRefsProvider)[workspaceKey] ?? const <GitHubWorkspaceRef>[])
        : const <GitHubWorkspaceRef>[];
    final activeSessionId =
        (!_hostRetired && currentHost == _ownerHost ? widget.leadSessionId : null) ??
        ref.watch(visibleNativeSessionProvider);

    return AppPage.list(
      key: GitHubWorkPage.pageKey,
      title: l10n.githubWorkTitle,
      subtitle: Text(l10n.githubWorkSubtitle),
      actions: [
        GlassIconButton(
          key: GitHubWorkPage.addRefButtonKey,
          icon: AppIcons.add,
          tooltip: l10n.commonAdd,
          onPressed: canEditRefs
              ? () => unawaited(_addRef(workspaceKey, ownerHost: currentHost, ownerIdentity: currentIdentity))
              : null,
        ),
      ],
      children: [
        if (workspaces.isNotEmpty)
          SettingsSection(
            children: [
              ListPageRow(
                icon: AppIcons.workspace,
                title: l10n.githubWorkWorkspaceLabel,
                value: workspace == null ? l10n.agentLaunchWorkspaceDefault : workspaceTitle(workspace),
                subtitle: workspace == null ? null : displayPath(workspace.path, local: local),
                onTap: workspaces.length > 1
                    ? () => unawaited(
                        _pickWorkspace(
                          workspaces,
                          workspace,
                          local,
                          ownerHost: currentHost,
                          ownerIdentity: currentIdentity,
                        ),
                      )
                    : null,
              ),
            ],
          ),
        SettingsSection(
          children: [
            if (!canEditRefs)
              ListPageRow(
                icon: AppIcons.info,
                iconColor: DshColors.of(context).warning,
                title: l10n.githubWorkHostIdentityRequired,
                titleMaxLines: 3,
                chevron: false,
              ),
            if (refs.isEmpty)
              ListPageRow(
                icon: AppIcons.info,
                iconColor: DshColors.of(context).info,
                title: l10n.githubWorkHostUnsupportedTitle,
                titleMaxLines: 2,
                subtitle: l10n.githubWorkHostUnsupportedBody,
                subtitleMaxLines: 4,
                chevron: false,
              )
            else
              for (final item in refs)
                ListPageRow(
                  key: GitHubWorkPage.refRowKey(item.canonicalUrl),
                  icon: item.isPullRequest ? AppIcons.fork : AppIcons.bug,
                  title: item.label,
                  badge: StatusChip(
                    tone: StatusTone.idle,
                    label: item.isPullRequest ? 'PR' : 'Issue',
                  ),
                  subtitle: item.canonicalUrl,
                  onTap: () => unawaited(
                    _openRefActions(
                      workspaceKey,
                      item,
                      workspace,
                      ownerHost: currentHost,
                      ownerIdentity: currentIdentity,
                    ),
                  ),
                ),
            ListPageRow(
              icon: AppIcons.add,
              title: l10n.commonAdd,
              subtitle: 'https://github.com/<owner>/<repo>/(issues|pull)/<number>',
              chevron: false,
              onTap: canEditRefs
                  ? () => unawaited(_addRef(workspaceKey, ownerHost: currentHost, ownerIdentity: currentIdentity))
                  : null,
            ),
          ],
        ),
        SettingsSection(
          children: [
            ListPageRow(
              key: GitHubWorkPage.startAgentKey,
              icon: AppIcons.play,
              title: l10n.githubWorkStartAgentInWorkspace,
              onTap: () async {
                final picked = await showAgentLaunchSheet(context, workspace: workspace);
                if (picked != null && context.mounted && _sameOwnerRead(currentHost, currentIdentity)) {
                  Navigator.of(context).popUntil((route) => route.isFirst);
                }
              },
            ),
            if (activeSessionId != null)
              ListPageRow(
                key: GitHubWorkPage.openTerminalKey,
                icon: AppIcons.terminal,
                title: l10n.githubWorkOpenTerminal,
                onTap: () {
                  if (!_sameOwnerRead(currentHost, currentIdentity)) return;
                  unawaited(
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(builder: (_) => TerminalPage(sessionId: activeSessionId)),
                    ),
                  );
                },
              ),
            ListPageRow(
              key: GitHubWorkPage.switchHostKey,
              icon: AppIcons.remoteHosts,
              title: l10n.githubWorkSwitchHost,
              onTap: () => unawaited(
                Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const RemoteScreen())),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
