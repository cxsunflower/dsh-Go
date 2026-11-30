// Standalone conversation workspace for external agents (Claude Code, Codex,
// Antigravity) used by the workbench launcher.
//
// * Touch chat surfaces render with DSH-Go native components, glass surfaces,
//   and ambient Theme/DshColors over the HomeShell wallpaper (transparent
//   Scaffold, zero vendor chrome colors).
// * Raw CLI xterm views retain the host-resolved ProviderTerminalPalette via
//   ProviderVisualSpec.
// * External new drafts render an immediate composer showing the agent,
//   configured model (selectable via `setModel` before first start), and
//   chat/CLI surface. First SEND calls `controller.start(key, prompt: exactText)`
//   and clears the draft only after ack when the draft still matches `exactText`.
// * Choosing CLI on a draft starts the real CLI shell via `controller.start(key)`
//   with no dummy prompt.
// * Subsequent sends reuse the SAME authentic `ownerSessionId` + `terminalId`
//   through `taskTerminalProvider` (`leadId: ownerSessionId`), respecting
//   writability, read-only lock, takeover claim, and reconnect.
// * Transcript polling is strictly gated by watching
//   `agentConversationTranscriptProvider(id)` only while on the chat surface
//   and app-resumed; switching to CLI or backgrounding drops the watch so
//   polling stops automatically.
// * Per-tab draft text, surface mode, and PageStorage scroll offsets (keyed by
//   host + tab) are restored across tab switches.
// * Historic conversations remain readable with explicit Resume by opaque id;
//   real missing CLI, auth/login, and rate-limit errors surface verbatim.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/agent_conversations_state.dart';
import '../../state/collaboration_state.dart';
import '../../state/hosts_state.dart';
import '../../state/read_list_identity.dart';
import '../../state/terminal_state.dart';
import '../../state/workspaces_state.dart';
import '../common/app_sheet.dart';
import '../common/side_insets.dart';
import '../common/status_dot.dart';
import '../shell/drawer/agent_sidebar_widgets.dart' show agentConversationDisplayTitle, isDshAgentId;
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'agent_brand_mark.dart';
import 'agent_conversation_actions.dart';
import 'collaboration_terminal_view.dart';
import 'provider_theme.dart';
import 'provider_transcript_widgets.dart';

class AgentConversationView extends ConsumerStatefulWidget {
  const AgentConversationView({
    super.key,
    required this.tab,
    this.onOpenDrawer,
  });

  final AgentConversationTab tab;
  final VoidCallback? onOpenDrawer;

  static Key viewKey(String agentId, String themeId) => ValueKey<String>('agent-conv-view-$agentId-$themeId');
  static Key headerKey(String agentId) => ValueKey<String>('agent-conv-header-$agentId');
  static Key transcriptListKey(String agentId) => ValueKey<String>('agent-conv-transcript-$agentId');
  static Key modelOptionKey(String model) => ValueKey<String>('agent-conv-model-option-$model');

  static const drawerButtonKey = ValueKey<String>('agent-conv-drawer');
  static const surfaceChatKey = ValueKey<String>('agent-conv-surface-chat');
  static const surfaceCliKey = ValueKey<String>('agent-conv-surface-cli');
  static const modelSelectorKey = ValueKey<String>('agent-conv-model-selector');
  static const composerKey = ValueKey<String>('agent-conv-composer');
  static const sendButtonKey = ValueKey<String>('agent-conv-send');
  static const composerCliButtonKey = ValueKey<String>('agent-conv-composer-cli');
  static const resumeButtonKey = ValueKey<String>('agent-conv-resume');
  static const retryTranscriptKey = ValueKey<String>('agent-conv-retry-transcript');
  static const openCliButtonKey = ValueKey<String>('agent-conv-open-cli');
  static const errorBannerKey = ValueKey<String>('agent-conv-error-banner');
  static const errorRetryButtonKey = ValueKey<String>('agent-conv-error-retry');
  static const errorNewAttemptButtonKey = ValueKey<String>('agent-conv-error-new-attempt');
  static const draftReadyCardKey = ValueKey<String>('agent-conv-draft-ready');
  static const refreshButtonKey = ValueKey<String>('agent-conv-refresh');
  static const actionsButtonKey = ValueKey<String>('agent-conversation-actions');
  static const runningTerminalBannerKey = ValueKey<String>('agent-conv-running-cli-banner');
  static const historicNoticeKey = ValueKey<String>('agent-conv-historic-notice');

  @override
  ConsumerState<AgentConversationView> createState() => _AgentConversationViewState();
}

class _AgentConversationViewState extends ConsumerState<AgentConversationView> {
  late final TextEditingController _composer;
  late final AppLifecycleListener _lifecycle;
  bool _appResumed = true;
  late String _activeTabKey;

  final Set<String> _startingKeys = <String>{};
  final Set<String> _resumingKeys = <String>{};
  final Set<String> _sendingLiveKeys = <String>{};
  final Set<String> _autoStartedCliDrafts = <String>{};
  final Set<String> _pendingTitleRejectionNotices = <String>{};
  final Map<String, ({Object error, bool isResume})> _errorsByTab = <String, ({Object error, bool isResume})>{};

  @override
  void initState() {
    super.initState();
    _activeTabKey = widget.tab.key;
    final initialTab = _findLiveTab(_activeTabKey) ?? widget.tab;
    _composer = TextEditingController(text: initialTab.draft);
    _lifecycle = AppLifecycleListener(
      onResume: () {
        if (!mounted) return;
        setState(() => _appResumed = true);
        final tab = _findLiveTab(_activeTabKey) ?? widget.tab;
        final key = _terminalKeyFor(tab.conversation);
        if (key != null) {
          ref.read(taskTerminalProvider(key).notifier).reconnectIfNeeded();
        }
      },
      onPause: () {
        if (!mounted) return;
        setState(() => _appResumed = false);
      },
    );
    _maybeScheduleCliDraftStart(initialTab);
  }

  @override
  void didUpdateWidget(AgentConversationView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.tab.key != widget.tab.key) {
      _activeTabKey = widget.tab.key;
      final nextTab = _findLiveTab(_activeTabKey) ?? widget.tab;
      _setComposerText(nextTab.draft);
      _maybeScheduleCliDraftStart(nextTab);
    } else {
      final live = _findLiveTab(_activeTabKey) ?? widget.tab;
      _maybeScheduleCliDraftStart(live);
    }
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _composer.dispose();
    super.dispose();
  }

  AgentConversationTab? _findLiveTab(String key) {
    final wb = ref.read(agentWorkbenchProvider);
    for (final candidate in wb.tabs) {
      if (candidate.key == key) return candidate;
    }
    return null;
  }

  void _setComposerText(String text) {
    if (_composer.text == text) return;
    _composer.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  void _maybeScheduleCliDraftStart(AgentConversationTab tab) {
    if (tab.conversation != null) return;
    if (tab.surface != 'cli') return;
    if (_startingKeys.contains(tab.key) || _autoStartedCliDrafts.contains(tab.key)) return;
    _autoStartedCliDrafts.add(tab.key);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final current = _findLiveTab(tab.key) ?? (widget.tab.key == tab.key ? widget.tab : null);
      if (current == null || current.conversation != null || current.surface != 'cli') return;
      unawaited(_startCliShell(current.key));
    });
  }

  Future<void> _startCliShell(String tabKey, {bool newAttempt = false}) async {
    if (_startingKeys.contains(tabKey)) return;
    setState(() {
      _startingKeys.add(tabKey);
      _errorsByTab.remove(tabKey);
    });
    try {
      // Deliberately no prompt argument — never send a dummy first prompt for CLI.
      await ref.read(agentWorkbenchProvider.notifier).start(tabKey, newAttempt: newAttempt);
    } catch (error) {
      if (!mounted) return;
      setState(() => _errorsByTab[tabKey] = (error: error, isResume: false));
    } finally {
      if (mounted) {
        setState(() => _startingKeys.remove(tabKey));
      }
    }
  }

  Future<void> _sendFirstPrompt(AgentConversationTab tab, {bool newAttempt = false}) async {
    final exactText = _composer.text;
    if (exactText.trim().isEmpty) return;
    final tabKey = tab.key;
    if (_startingKeys.contains(tabKey)) return;

    setState(() {
      _startingKeys.add(tabKey);
      _errorsByTab.remove(tabKey);
    });
    try {
      await ref.read(agentWorkbenchProvider.notifier).start(tabKey, prompt: exactText, newAttempt: newAttempt);
      if (!mounted) return;
      // Controller clears `tab.draft` only when `prompt == t.draft`.
      // Mirror the clear into `_composer` only if the user hasn't edited it.
      if (_activeTabKey == tabKey && _composer.text == exactText) {
        _composer.clear();
      }
    } catch (error) {
      if (!mounted) return;
      setState(() => _errorsByTab[tabKey] = (error: error, isResume: false));
    } finally {
      if (mounted) {
        setState(() => _startingKeys.remove(tabKey));
      }
    }
  }

  Future<void> _sendLiveTerminal(AgentConversationTab tab, TaskTerminalKey terminalKey) async {
    final exactText = _composer.text;
    if (exactText.trim().isEmpty) return;
    final tabKey = tab.key;
    if (_sendingLiveKeys.contains(tabKey)) return;
    setState(() => _sendingLiveKeys.add(tabKey));
    try {
      final ok = await ref.read(taskTerminalProvider(terminalKey).notifier).sendLine(exactText);
      if (!ok || !mounted) return;
      final liveTab = _findLiveTab(tabKey);
      if (liveTab != null && liveTab.draft == exactText) {
        ref.read(agentWorkbenchProvider.notifier).setDraft(tabKey, '');
      }
      if (_activeTabKey == tabKey && _composer.text == exactText) {
        _composer.clear();
      }
    } finally {
      if (mounted) {
        setState(() => _sendingLiveKeys.remove(tabKey));
      }
    }
  }

  Future<void> _resumeConversation(String tabKey) async {
    if (_resumingKeys.contains(tabKey)) return;
    setState(() {
      _resumingKeys.add(tabKey);
      _errorsByTab.remove(tabKey);
    });
    try {
      await ref.read(agentWorkbenchProvider.notifier).resume(tabKey);
    } catch (error) {
      if (!mounted) return;
      setState(() => _errorsByTab[tabKey] = (error: error, isResume: true));
    } finally {
      if (mounted) {
        setState(() => _resumingKeys.remove(tabKey));
      }
    }
  }

  Future<void> _reloadConversation(AgentConversationTab tab) async {
    final tabKey = tab.key;
    if (_resumingKeys.contains(tabKey) || _startingKeys.contains(tabKey)) return;
    final prevTerminalKey = _terminalKeyFor(tab.conversation);
    setState(() {
      _resumingKeys.add(tabKey);
      _errorsByTab.remove(tabKey);
    });
    try {
      final updated = await ref.read(agentWorkbenchProvider.notifier).reload(tabKey);
      if (!mounted) return;
      ref.invalidate(agentConversationTranscriptProvider(updated.id));
      ref.invalidate(agentConversationHistoryProvider);
      final nextTerminalKey = _terminalKeyFor(updated);
      if (nextTerminalKey != null && nextTerminalKey == prevTerminalKey) {
        ref.read(taskTerminalProvider(nextTerminalKey).notifier).reconnect();
      }
    } catch (error) {
      if (!mounted) return;
      setState(() => _errorsByTab[tabKey] = (error: error, isResume: true));
    } finally {
      if (mounted) {
        setState(() => _resumingKeys.remove(tabKey));
      }
    }
  }

  /// Shows the host's refusal of a user-chosen title once for the conversation
  /// that is currently visible, then claims it so it can never double-show. The
  /// rejection set is already scoped to the current host/identity by the
  /// provider; re-check both across the frame so a host switch cannot surface a
  /// stale notice.
  void _maybeShowTitleRejectionNotice(String conversationId) {
    if (!_pendingTitleRejectionNotices.add(conversationId)) return;
    final host = ref.read(activeHostProvider);
    final identity = ref.read(readListIdentityProvider);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pendingTitleRejectionNotices.remove(conversationId);
      if (!mounted) return;
      if (ref.read(activeHostProvider) != host || ref.read(readListIdentityProvider) != identity) return;
      final claimed = ref.read(agentConversationTitleRejectionsProvider.notifier).acknowledge(conversationId);
      if (!claimed) return;
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(context.l10n.shellRenameFailed), persist: false));
    });
  }

  void _selectSurface(AgentConversationTab tab, String nextSurface) {
    if (tab.surface == nextSurface) return;
    FocusManager.instance.primaryFocus?.unfocus();
    ref.read(agentWorkbenchProvider.notifier).setSurface(tab.key, nextSurface);
    if (nextSurface == 'cli' && tab.conversation == null) {
      _autoStartedCliDrafts.add(tab.key);
      unawaited(_startCliShell(tab.key));
    }
  }

  Future<void> _pickModel(
    AgentConversationTab tab,
    AgentConversationAgent catalogAgent,
    String? currentModel,
  ) async {
    final l10n = context.l10n;
    final models = catalogAgent.models;
    if (models.isEmpty) return;
    final chosen = await showAppSheet<String>(
      context,
      builder: (sheet) {
        final theme = Theme.of(sheet);
        final colors = theme.colorScheme;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetHeader(l10n.agentConvSelectModel, leading: AgentBrandMark(agentId: tab.agent, size: 22)),
            Flexible(
              child: SingleChildScrollView(
                padding: EdgeInsets.only(bottom: MediaQuery.paddingOf(sheet).bottom + 12),
                child: SheetGroup(
                  children: [
                    for (final model in models)
                      Builder(
                        builder: (context) {
                          final selected = model == currentModel;
                          return ListTile(
                            key: AgentConversationView.modelOptionKey(model),
                            dense: true,
                            contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
                            title: Text(
                              model,
                              style: AppType.mono(
                                size: 13.5,
                                weight: selected ? FontWeight.w700 : FontWeight.w500,
                                color: selected ? colors.primary : colors.onSurface,
                              ),
                            ),
                            trailing: selected
                                ? Icon(AppIcons.selected, size: 18, color: colors.primary)
                                : null,
                            onTap: () => Navigator.pop(sheet, model),
                          );
                        },
                      ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
    if (chosen == null || !mounted) return;
    ref.read(agentWorkbenchProvider.notifier).setModel(tab.key, chosen);
  }

  Future<void> _inspectModel(String model) async {
    final l10n = context.l10n;
    await showAppSheet<void>(
      context,
      builder: (sheet) {
        final colors = Theme.of(sheet).colorScheme;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetHeader(l10n.agentConvDraftModelLabel, leading: AgentBrandMark(agentId: widget.tab.agent, size: 22)),
            Padding(
              padding: EdgeInsets.only(bottom: MediaQuery.paddingOf(sheet).bottom + 12),
              child: SheetGroup(
                children: [
                  ListTile(
                    dense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                    leading: Icon(AppIcons.modelItem, size: 18, color: colors.primary),
                    title: Text(
                      model,
                      style: AppType.mono(
                        size: 13.5,
                        weight: FontWeight.w600,
                        color: colors.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final ambient = Theme.of(context);
    final workbench = ref.watch(agentWorkbenchProvider);
    AgentConversationTab tab = widget.tab;
    for (final candidate in workbench.tabs) {
      if (candidate.key == widget.tab.key) {
        tab = candidate;
        break;
      }
    }

    final catalog = ref.watch(agentConversationCatalogProvider).value;
    AgentConversationAgent? catalogAgent;
    if (catalog != null) {
      for (final entry in catalog) {
        if (entry.id == tab.agent) {
          catalogAgent = entry;
          break;
        }
      }
    }

    final host = ref.watch(activeHostProvider);
    final hostKey = '${host.kind.name}:${host.id}';

    final conversation = tab.conversation;
    // Surface a host-refused explicit title once on the visible conversation.
    final titleRejections = ref.watch(agentConversationTitleRejectionsProvider);
    if (conversation != null && titleRejections.contains(conversation.id)) {
      _maybeShowTitleRejectionNotice(conversation.id);
    }
    final knownTitles = ref.watch(agentConversationTitlesProvider);
    AgentConversation? hostRow;
    if (conversation != null && !isDshAgentId(tab.agent)) {
      final selectedWorkspace = ref.watch(selectedWorkspaceProvider);
      final primary = ref.watch(agentConversationHistoryProvider(currentHostOpenHistoryQuery(selectedWorkspace))).value;
      hostRow = primary?.conversations.where((c) => c.id == conversation.id).firstOrNull;
      if (hostRow == null && selectedWorkspace != null && primary != null) {
        final all = ref.watch(agentConversationHistoryProvider(const AgentHistoryQuery(scope: 'all'))).value;
        hostRow = all?.conversations.where((c) => c.id == conversation.id).firstOrNull;
      }
    }
    final actionConversation = hostRow ?? conversation;
    final headerTitle = _resolveHeaderTitle(
      l10n: l10n,
      tab: tab,
      conversation: conversation,
      hostRow: hostRow,
      knownTitles: knownTitles,
    );
    final statusOverride = _nonEmpty(hostRow?.status);
    final supportsChat = catalogAgent?.chat ?? true;
    final supportsCli = catalogAgent?.cli ?? true;
    final effectiveSurface = switch (tab.surface) {
      'cli' when supportsCli => 'cli',
      'chat' when supportsChat => 'chat',
      _ => supportsChat ? 'chat' : 'cli',
    };

    final hostTheme = _nonEmpty(conversation?.theme) ?? _nonEmpty(tab.theme) ?? _nonEmpty(catalogAgent?.theme);
    final spec = ProviderVisualSpec.of(tab.agent, ambient.brightness, hostTheme: hostTheme);
    final agent = CollaborationAgent.tryParse(tab.agent);

    final effectiveModel = _nonEmpty(conversation?.model) ?? _nonEmpty(tab.model) ?? _nonEmpty(catalogAgent?.model);
    final effectiveCwd = _nonEmpty(conversation?.cwd) ?? _nonEmpty(tab.cwd);
    final terminalKey = _terminalKeyFor(conversation);
    // Watch taskTerminalProvider at view level so switching between Chat and
    // CLI keeps the exact same PTY attachment without re-creating or dropping.
    final terminalState = terminalKey == null ? null : ref.watch(taskTerminalProvider(terminalKey));
    if (terminalKey != null) {
      ref.listen(taskTerminalProvider(terminalKey), (prev, next) {
        if (prev?.phase != next.phase &&
            (next.phase == TerminalPhase.ended || next.phase == TerminalPhase.missing)) {
          ref.invalidate(agentConversationHistoryProvider);
        }
      });
    }

    // Poll transcript strictly while mounted on the chat surface and resumed.
    final watchTranscript = conversation != null && effectiveSurface == 'chat' && _appResumed;
    if (watchTranscript) {
      ref.listen(agentConversationTranscriptProvider(conversation.id), (prev, next) {
        final prevItems = prev?.value;
        final nextItems = next.value;
        if (prevItems != null && nextItems != null && !next.isLoading && nextItems.length != prevItems.length) {
          ref.invalidate(agentConversationHistoryProvider);
        }
      });
    }
    final transcriptAsync = watchTranscript
        ? ref.watch(agentConversationTranscriptProvider(conversation.id))
        : null;

    final starting = _startingKeys.contains(tab.key);
    final resuming = _resumingKeys.contains(tab.key);
    final sendingLive = _sendingLiveKeys.contains(tab.key) || (terminalState?.sending ?? false);
    final tabError = _errorsByTab[tab.key];

    final padding = MediaQuery.paddingOf(context);
    final canEditModel = conversation == null && !starting && catalogAgent != null && catalogAgent.models.isNotEmpty;

    final terminalEnded =
        terminalState?.phase == TerminalPhase.ended || terminalState?.phase == TerminalPhase.missing;
    final hasLiveTerminal = terminalKey != null && !terminalEnded;
    final outerScaffold = widget.onOpenDrawer == null ? Scaffold.maybeOf(context) : null;
    final effectiveOpenDrawer =
        widget.onOpenDrawer ?? (outerScaffold != null && outerScaffold.hasDrawer ? outerScaffold.openDrawer : null);

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: dshSystemOverlay(ambient.brightness),
      child: Scaffold(
        key: AgentConversationView.viewKey(spec.agentId, spec.themeId),
        backgroundColor: Colors.transparent,
        body: SideSafeArea(
          child: Padding(
            padding: EdgeInsets.only(top: padding.top),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _AgentConversationHeader(
                  spec: spec,
                  tab: tab,
                  conversation: conversation,
                  title: headerTitle,
                  statusOverride: statusOverride,
                  surface: effectiveSurface,
                  supportsChat: supportsChat,
                  supportsCli: supportsCli,
                  effectiveModel: effectiveModel,
                  effectiveCwd: effectiveCwd,
                  canSelectModel: canEditModel,
                  resuming: resuming,
                  showEndedResume:
                      effectiveSurface == 'cli' && conversation != null && terminalEnded && conversation.canResume,
                  onOpenDrawer: effectiveOpenDrawer,
                  onSurface: (next) => _selectSurface(tab, next),
                  onSelectModel: canEditModel
                      ? () => unawaited(_pickModel(tab, catalogAgent!, effectiveModel))
                      : null,
                  onInspectModel: !canEditModel && effectiveModel != null
                      ? () => unawaited(_inspectModel(effectiveModel))
                      : null,
                  onRefresh: conversation == null || resuming || starting
                      ? null
                      : (effectiveSurface == 'cli' || hasLiveTerminal)
                      ? () => unawaited(_reloadConversation(tab))
                      : () {
                          ref.invalidate(agentConversationTranscriptProvider(conversation.id));
                          ref.invalidate(agentConversationHistoryProvider);
                        },
                  onResume: conversation != null && conversation.canResume
                      ? () => unawaited(_resumeConversation(tab.key))
                      : null,
                  onActions: () => unawaited(
                    showAgentConversationActions(
                      context,
                      ref,
                      title: headerTitle,
                      conversation: actionConversation,
                      tab: tab,
                    ),
                  ),
                ),
                Expanded(
                  child: effectiveSurface == 'cli'
                      ? _CliSurfacePane(
                          spec: spec,
                          agentId: tab.agent,
                          conversation: conversation,
                          terminalKey: terminalKey,
                          starting: starting,
                          resuming: resuming,
                          tabError: tabError,
                          bottomPadding: padding.bottom,
                          onRetryStart: () => unawaited(_startCliShell(tab.key)),
                          onStartNewAttempt: conversation == null &&
                                  tabError != null &&
                                  _canStartNewAttempt(tabError.error, isResume: tabError.isResume)
                              ? () => unawaited(_startCliShell(tab.key, newAttempt: true))
                              : null,
                          onResume: conversation != null && conversation.canResume
                              ? () => unawaited(_resumeConversation(tab.key))
                              : null,
                        )
                      : _ChatSurfacePane(
                          spec: spec,
                          agent: agent,
                          tab: tab,
                          conversation: conversation,
                          effectiveCwd: effectiveCwd,
                          supportsCli: supportsCli,
                          hostKey: hostKey,
                          transcriptAsync: transcriptAsync,
                          terminalKey: terminalKey,
                          terminalState: terminalState,
                          hasLiveTerminal: hasLiveTerminal,
                          starting: starting,
                          resuming: resuming,
                          sendingLive: sendingLive,
                          tabError: tabError,
                          composerController: _composer,
                          onDraftChanged: (text) =>
                              ref.read(agentWorkbenchProvider.notifier).setDraft(tab.key, text),
                          onSendDraft: () => unawaited(_sendFirstPrompt(tab)),
                          onSendLive: terminalKey == null
                              ? null
                              : () => unawaited(_sendLiveTerminal(tab, terminalKey)),
                          onOpenCli: supportsCli ? () => _selectSurface(tab, 'cli') : null,
                          onRetryTranscript: conversation == null
                              ? null
                              : () => ref.invalidate(agentConversationTranscriptProvider(conversation.id)),
                          onResume: conversation != null && conversation.canResume
                              ? () => unawaited(_resumeConversation(tab.key))
                              : null,
                          onRetryActionError: tabError == null
                              ? null
                              : () {
                                  if (tabError.isResume) {
                                    unawaited(_resumeConversation(tab.key));
                                  } else if (_composer.text.trim().isNotEmpty) {
                                    unawaited(_sendFirstPrompt(tab));
                                  } else {
                                    setState(() => _errorsByTab.remove(tab.key));
                                  }
                                },
                          onStartNewAttempt: conversation == null &&
                                  tabError != null &&
                                  _canStartNewAttempt(tabError.error, isResume: tabError.isResume)
                              ? () {
                                  if (_composer.text.trim().isNotEmpty) {
                                    unawaited(_sendFirstPrompt(tab, newAttempt: true));
                                  } else {
                                    unawaited(_startCliShell(tab.key, newAttempt: true));
                                  }
                                }
                              : null,
                          onTakeOver: terminalKey == null
                              ? null
                              : () => ref.read(taskTerminalProvider(terminalKey).notifier).reconnect(),
                          onUnlockReadOnly: terminalKey == null
                              ? null
                              : () => ref.read(taskTerminalProvider(terminalKey).notifier).setReadOnlyLocked(false),
                          onReconnect: terminalKey == null
                              ? null
                              : () => ref.read(taskTerminalProvider(terminalKey).notifier).reconnect(),
                          l10n: l10n,
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ── Top bar (native DSH compact floating glass header) ──────────────────────

class _AgentConversationHeader extends StatelessWidget {
  const _AgentConversationHeader({
    required this.spec,
    required this.tab,
    required this.conversation,
    required this.title,
    this.statusOverride,
    required this.surface,
    required this.supportsChat,
    required this.supportsCli,
    required this.effectiveModel,
    required this.effectiveCwd,
    required this.canSelectModel,
    required this.resuming,
    required this.showEndedResume,
    required this.onOpenDrawer,
    required this.onSurface,
    required this.onSelectModel,
    required this.onInspectModel,
    required this.onRefresh,
    required this.onResume,
    required this.onActions,
  });

  final ProviderVisualSpec spec;
  final AgentConversationTab tab;
  final AgentConversation? conversation;
  final String title;
  final String? statusOverride;
  final String surface;
  final bool supportsChat;
  final bool supportsCli;
  final String? effectiveModel;
  final String? effectiveCwd;
  final bool canSelectModel;
  final bool resuming;
  final bool showEndedResume;
  final VoidCallback? onOpenDrawer;
  final ValueChanged<String> onSurface;
  final VoidCallback? onSelectModel;
  final VoidCallback? onInspectModel;
  final VoidCallback? onRefresh;
  final VoidCallback? onResume;
  final VoidCallback? onActions;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final providerName = agentDisplayName(tab.agent, l10n);
    final statusKey = conversation == null ? 'draft' : (statusOverride ?? conversation!.status);
    final statusLabel = _statusLabel(l10n, statusKey);
    final workspaceTail = _basename(effectiveCwd);
    final showProviderInSubtitle = title != providerName;
    final hasModelControl = effectiveModel != null || canSelectModel;
    final modelLabel = effectiveModel ?? l10n.agentConvModelDefault;
    final modelTooltip = l10n.viewModelLabel(modelLabel);
    final hasResumeButton = showEndedResume && onResume != null;
    final hasRefreshButton = !hasResumeButton && onRefresh != null;

    return Padding(
      key: AgentConversationView.headerKey(spec.agentId),
      padding: const EdgeInsets.fromLTRB(AppSpace.floatInset, AppSpace.sm, AppSpace.floatInset, AppSpace.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          BackdropGroup(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final rowWidth = constraints.maxWidth;
                final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
                final compactLayout = rowWidth < 360 || (rowWidth - 50) < 320 * textScale;
                final gap = compactLayout ? 6.0 : AppSpace.sm;
                final lead = onOpenDrawer != null ? 42.0 + gap : 0.0;
                final trailing =
                    (hasResumeButton
                        ? gap + 96.0
                        : hasRefreshButton
                        ? gap + 42.0
                        : 0.0) +
                    (onActions != null ? gap + 42.0 : 0.0);
                // Room for the title pill beside the chrome controls.
                final remaining = rowWidth - lead - trailing;
                // Chrome inside the title pill: brand mark + gap + padding.
                final pillChrome = compactLayout ? 46.0 : 59.0;
                // The title must keep a readable line; below this the model
                // control moves out of the way instead of shrinking the title.
                final minTitleText = 64.0 * textScale;
                const modelIcon = 46.0;
                // A labelled model pill may ellipsize its name, but it must not
                // take so much that the title disappears (the emulator's ~32px
                // title box).
                final labelledModelWidth = (remaining - gap - minTitleText - pillChrome).clamp(88.0, 200.0);
                String titleModeFor(double pillWidth) => pillWidth - pillChrome >= minTitleText ? 'text' : 'none';
                // On compact rows the three chrome buttons (model, reload, More)
                // squeeze the title pill: once it can no longer show a readable
                // name beside them the title keeps the whole first row and the
                // controls wrap beneath it. This is what keeps the title visible
                // on the 274dp emulator and at 320dp with large text.
                final minTitlePill = compactLayout ? 180.0 : 0.0;
                double titlePillWidthFor(double modelWidth) => remaining - gap - modelWidth;
                final labelTitleWidth = titlePillWidthFor(labelledModelWidth);
                final iconTitleWidth = titlePillWidthFor(modelIcon);
                // 1) model label + More circle beside the title (roomy rows),
                // 2) compact model icon + More glyph (phone rows),
                // 3) chrome controls on a second row, the title keeping the
                //    whole first row (274dp emulator, 320dp at large text).
                // Even with no model control the title only gets `remaining`
                // beside the reload/More/Resume chrome, so validate that width
                // too instead of forcing a single row that clips the name
                // (model-less historic conversations at 274dp, and worse with
                // the 96dp header Resume).
                final singleWithLabel = hasModelControl
                    ? (titleModeFor(labelTitleWidth) == 'text' && labelTitleWidth >= minTitlePill)
                    : (titleModeFor(remaining) == 'text' && remaining >= minTitlePill);
                final singleWithIcon =
                    !singleWithLabel &&
                    hasModelControl &&
                    titleModeFor(iconTitleWidth) == 'text' &&
                    iconTitleWidth >= minTitlePill;
                final stacked = !singleWithLabel && !singleWithIcon;
                final useModelPill = hasModelControl && singleWithLabel;
                // The compact model icon must also render when the controls wrap
                // to the second row, otherwise the model becomes unreachable.
                final useModelIcon = hasModelControl && (singleWithIcon || stacked);
                final maxModelWidth = labelledModelWidth;

                final subtitleDetail = showProviderInSubtitle
                    ? (compactLayout || workspaceTail == null ? providerName : '$providerName · $workspaceTail')
                    : workspaceTail;
                final subtitleText = subtitleDetail == null ? statusLabel : '$statusLabel · $subtitleDetail';

                final titlePill = ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 42),
                  child: GlassSurface(
                    tier: GlassTier.chrome,
                    stadium: true,
                    grouped: true,
                    padding: EdgeInsets.symmetric(horizontal: compactLayout ? 12 : 14, vertical: 5),
                    child: Row(
                      children: [
                        if (!compactLayout) ...[
                          AgentBrandMark(agentId: tab.agent, size: 22),
                          const SizedBox(width: 9),
                        ],
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisAlignment: MainAxisAlignment.center,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Row(
                                children: [
                                  if (compactLayout) ...[
                                    AgentBrandMark(agentId: tab.agent, size: 16),
                                    const SizedBox(width: 6),
                                  ],
                                  Expanded(
                                    child: Text(
                                      title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.titleSmall?.copyWith(
                                        fontSize: 14.5,
                                        fontWeight: FontWeight.w600,
                                        height: 1.25,
                                        color: colors.onSurface,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 2),
                              Row(
                                children: [
                                  StatusDot(tone: _statusTone(statusKey), size: 6),
                                  const SizedBox(width: 5),
                                  Flexible(
                                    child: Text(
                                      subtitleText,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.labelSmall?.copyWith(
                                        fontSize: 11,
                                        height: 1.2,
                                        color: dsh.textTertiary,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                );

                final drawerButton = onOpenDrawer == null
                    ? null
                    : SizedBox.square(
                        dimension: 42,
                        child: GlassSurface(
                          key: AgentConversationView.drawerButtonKey,
                          tier: GlassTier.chrome,
                          circle: true,
                          grouped: true,
                          onTap: onOpenDrawer,
                          child: Tooltip(
                            message: l10n.agentConvOpenDrawer,
                            child: Center(child: Icon(AppIcons.menu, size: 20, color: colors.onSurface)),
                          ),
                        ),
                      );

                List<Widget> controls({required bool leadingGap}) => [
                  if (hasModelControl) ...[
                    if (leadingGap) SizedBox(width: gap),
                    if (useModelPill)
                      ConstrainedBox(
                        constraints: BoxConstraints(minHeight: 42, maxWidth: maxModelWidth),
                        child: GlassSurface(
                          key: canSelectModel ? AgentConversationView.modelSelectorKey : null,
                          tier: GlassTier.chrome,
                          stadium: true,
                          grouped: true,
                          onTap: canSelectModel ? onSelectModel : onInspectModel,
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                          child: Tooltip(
                            message: modelTooltip,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Flexible(
                                  child: Text(
                                    modelLabel,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.labelMedium?.copyWith(
                                      fontSize: 12.5,
                                      fontWeight: canSelectModel ? FontWeight.w600 : FontWeight.w500,
                                      color: colors.onSurface,
                                    ),
                                  ),
                                ),
                                if (canSelectModel) ...[
                                  const SizedBox(width: 3),
                                  Icon(AppIcons.expand, size: 15, color: colors.onSurfaceVariant),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                    if (useModelIcon)
                      _CompactModelButton(
                        canSelectModel: canSelectModel,
                        tooltip: modelTooltip,
                        onTap: canSelectModel ? onSelectModel : onInspectModel,
                      ),
                  ],
                  if (hasResumeButton) ...[
                    SizedBox(width: gap),
                    FilledButton(
                      key: AgentConversationView.resumeButtonKey,
                      onPressed: resuming ? null : onResume,
                      style: FilledButton.styleFrom(
                        backgroundColor: colors.primary,
                        foregroundColor: colors.onPrimary,
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        minimumSize: const Size(0, 38),
                        shape: const StadiumBorder(),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: resuming
                          ? SizedBox.square(
                              dimension: 14,
                              child: CircularProgressIndicator(strokeWidth: 1.8, color: colors.onPrimary),
                            )
                          : Text(
                              l10n.agentConvResumeAction,
                              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                            ),
                    ),
                  ] else if (hasRefreshButton) ...[
                    SizedBox(width: gap),
                    SizedBox.square(
                      dimension: 42,
                      child: GlassSurface(
                        key: AgentConversationView.refreshButtonKey,
                        tier: GlassTier.chrome,
                        circle: true,
                        grouped: true,
                        onTap: onRefresh,
                        child: Tooltip(
                          message: l10n.agentConvReload,
                          child: Center(child: Icon(AppIcons.refresh, size: 18, color: colors.onSurfaceVariant)),
                        ),
                      ),
                    ),
                  ],
                  if (onActions != null) ...[
                    SizedBox(width: gap),
                    SizedBox.square(
                      dimension: 42,
                      child: Semantics(
                        button: true,
                        label: l10n.commonMore,
                        onTap: onActions,
                        excludeSemantics: true,
                        child: GlassSurface(
                          key: AgentConversationView.actionsButtonKey,
                          tier: GlassTier.chrome,
                          circle: true,
                          grouped: true,
                          onTap: onActions,
                          child: Tooltip(
                            message: l10n.commonMore,
                            child: Center(child: Icon(AppIcons.more, size: 20, color: colors.onSurface)),
                          ),
                        ),
                      ),
                    ),
                  ],
                ];

                if (stacked) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          if (drawerButton != null) ...[drawerButton, SizedBox(width: gap)],
                          Expanded(child: titlePill),
                        ],
                      ),
                      if (controls(leadingGap: false).isNotEmpty) ...[
                        SizedBox(height: gap),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: controls(leadingGap: false),
                        ),
                      ],
                    ],
                  );
                }

                return Row(
                  children: [
                    if (drawerButton != null) ...[drawerButton, SizedBox(width: gap)],
                    Expanded(child: titlePill),
                    ...controls(leadingGap: true),
                  ],
                );
              },
            ),
          ),
          if (supportsChat && supportsCli) ...[
            const SizedBox(height: AppSpace.sm),
            ProviderSurfaceSwitcher<String>(
              spec: spec,
              value: surface,
              leftValue: 'chat',
              leftIcon: AppIcons.chat,
              leftLabel: l10n.agentConvSurfaceChat,
              leftKey: AgentConversationView.surfaceChatKey,
              rightValue: 'cli',
              rightIcon: AppIcons.terminal,
              rightLabel: l10n.agentConvSurfaceCli,
              rightKey: AgentConversationView.surfaceCliKey,
              onChanged: onSurface,
            ),
          ],
        ],
      ),
    );
  }
}

class _CompactModelButton extends StatelessWidget {
  const _CompactModelButton({
    required this.canSelectModel,
    required this.tooltip,
    required this.onTap,
  });

  final bool canSelectModel;
  final String tooltip;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    if (canSelectModel) {
      return ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 42),
        child: GlassSurface(
          key: AgentConversationView.modelSelectorKey,
          tier: GlassTier.chrome,
          stadium: true,
          grouped: true,
          onTap: onTap,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Tooltip(
            message: tooltip,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(AppIcons.model, size: 17, color: colors.onSurface),
                const SizedBox(width: 2),
                Icon(AppIcons.expand, size: 14, color: colors.onSurfaceVariant),
              ],
            ),
          ),
        ),
      );
    }
    return SizedBox.square(
      dimension: 42,
      child: GlassSurface(
        tier: GlassTier.chrome,
        circle: true,
        grouped: true,
        onTap: onTap,
        child: Tooltip(
          message: tooltip,
          child: Center(
            child: Icon(AppIcons.model, size: 18, color: colors.onSurfaceVariant),
          ),
        ),
      ),
    );
  }
}

// ── Chat (touch transcript + draft + historic resume) pane ───────────────────

class _ChatSurfacePane extends StatelessWidget {
  const _ChatSurfacePane({
    required this.spec,
    required this.agent,
    required this.tab,
    required this.conversation,
    required this.effectiveCwd,
    required this.supportsCli,
    required this.hostKey,
    required this.transcriptAsync,
    required this.terminalKey,
    required this.terminalState,
    required this.hasLiveTerminal,
    required this.starting,
    required this.resuming,
    required this.sendingLive,
    required this.tabError,
    required this.composerController,
    required this.onDraftChanged,
    required this.onSendDraft,
    required this.onSendLive,
    required this.onOpenCli,
    required this.onRetryTranscript,
    required this.onResume,
    required this.onRetryActionError,
    this.onStartNewAttempt,
    required this.onTakeOver,
    required this.onUnlockReadOnly,
    required this.onReconnect,
    required this.l10n,
  });

  final ProviderVisualSpec spec;
  final CollaborationAgent? agent;
  final AgentConversationTab tab;
  final AgentConversation? conversation;
  final String? effectiveCwd;
  final bool supportsCli;
  final String hostKey;
  final AsyncValue<List<CollaborationItem>>? transcriptAsync;
  final TaskTerminalKey? terminalKey;
  final TaskTerminalState? terminalState;
  final bool hasLiveTerminal;
  final bool starting;
  final bool resuming;
  final bool sendingLive;
  final ({Object error, bool isResume})? tabError;
  final TextEditingController composerController;
  final ValueChanged<String> onDraftChanged;
  final VoidCallback onSendDraft;
  final VoidCallback? onSendLive;
  final VoidCallback? onOpenCli;
  final VoidCallback? onRetryTranscript;
  final VoidCallback? onResume;
  final VoidCallback? onRetryActionError;
  final VoidCallback? onStartNewAttempt;
  final VoidCallback? onTakeOver;
  final VoidCallback? onUnlockReadOnly;
  final VoidCallback? onReconnect;
  final L10n l10n;

  @override
  Widget build(BuildContext context) {
    final isDraft = conversation == null;

    final Widget body;
    if (isDraft) {
      body = _DraftReadyCanvas(
        agent: agent,
        agentId: tab.agent,
        displayName: tab.displayName,
        effectiveCwd: effectiveCwd,
        starting: starting,
      );
    } else {
      body = _TranscriptBody(
        spec: spec,
        agent: agent,
        conversation: conversation!,
        hostKey: hostKey,
        tabKey: tab.key,
        transcriptAsync: transcriptAsync,
        hasTerminal: terminalKey != null,
        supportsCli: supportsCli,
        onRetryTranscript: onRetryTranscript,
        onOpenCli: onOpenCli,
      );
    }

    final Widget bottomArea;
    if (isDraft) {
      bottomArea = ProviderComposerBar(
        spec: spec,
        agent: agent,
        controller: composerController,
        canType: true,
        busy: starting,
        hint: _draftComposerHint(l10n, agent, tab.agent),
        onChanged: onDraftChanged,
        onSend: onSendDraft,
        showTerminalShortcut: supportsCli && onOpenCli != null,
        onOpenTerminal: onOpenCli,
        terminalTooltip: l10n.agentConvSurfaceCli,
        fieldKey: AgentConversationView.composerKey,
        sendKey: AgentConversationView.sendButtonKey,
        terminalShortcutKey: AgentConversationView.composerCliButtonKey,
      );
    } else if (hasLiveTerminal) {
      final canType = terminalState?.canType ?? false;
      bottomArea = ProviderComposerBar(
        spec: spec,
        agent: agent,
        controller: composerController,
        canType: canType,
        busy: sendingLive,
        hint: _liveComposerHint(l10n, agent, terminalState),
        onChanged: onDraftChanged,
        onSend: onSendLive,
        showTerminalShortcut: supportsCli && onOpenCli != null,
        onOpenTerminal: onOpenCli,
        terminalTooltip: l10n.agentConvSurfaceCli,
        terminalState: terminalState,
        onTakeOver: onTakeOver,
        onUnlockReadOnly: onUnlockReadOnly,
        onReconnect: onReconnect,
        fieldKey: AgentConversationView.composerKey,
        sendKey: AgentConversationView.sendButtonKey,
        terminalShortcutKey: AgentConversationView.composerCliButtonKey,
      );
    } else {
      bottomArea = _HistoricResumeFooter(
        canResume: conversation!.canResume,
        resuming: resuming,
        onResume: onResume,
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (tabError != null)
          _ProviderErrorBanner(
            error: tabError!.error,
            isResume: tabError!.isResume,
            onRetry: onRetryActionError,
            onStartNewAttempt: onStartNewAttempt,
          ),
        Expanded(child: body),
        bottomArea,
      ],
    );
  }
}

class _DraftReadyCanvas extends StatelessWidget {
  const _DraftReadyCanvas({
    required this.agent,
    required this.agentId,
    this.displayName,
    required this.effectiveCwd,
    required this.starting,
  });

  final CollaborationAgent? agent;
  final String agentId;
  final String? displayName;
  final String? effectiveCwd;
  final bool starting;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final providerName = agentDisplayName(agentId, l10n);
    final customTitle = _nonEmpty(displayName);
    final workspaceTail = _basename(effectiveCwd) ?? _nonEmpty(effectiveCwd);

    return Align(
      alignment: const Alignment(0, -0.18),
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: AppSpace.xxl, vertical: AppSpace.xl),
        child: ConstrainedBox(
          key: AgentConversationView.draftReadyCardKey,
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              AgentBrandMark(agentId: agent?.id ?? agentId, size: 40, framed: true),
              const SizedBox(height: AppSpace.md),
              Text(
                customTitle ?? l10n.agentConvDraftReadyTitle(providerName),
                textAlign: TextAlign.center,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: colors.onSurface,
                ),
              ),
              const SizedBox(height: AppSpace.xs),
              Text(
                l10n.agentConvDraftReadyHint,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  height: 1.45,
                  color: dsh.textTertiary,
                ),
              ),
              if (workspaceTail != null) ...[
                const SizedBox(height: AppSpace.md),
                GlassSurface(
                  tier: GlassTier.pill,
                  stadium: true,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(AppIcons.workspace, size: 13, color: dsh.textTertiary),
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(
                          workspaceTail,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontSize: 12,
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              if (starting) ...[
                const SizedBox(height: AppSpace.lg),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox.square(
                      dimension: 14,
                      child: CircularProgressIndicator(strokeWidth: 1.8, color: colors.primary),
                    ),
                    const SizedBox(width: AppSpace.sm),
                    Flexible(
                      child: Text(
                        l10n.agentConvStartingSession(providerName),
                        style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _TranscriptBody extends StatelessWidget {
  const _TranscriptBody({
    required this.spec,
    required this.agent,
    required this.conversation,
    required this.hostKey,
    required this.tabKey,
    required this.transcriptAsync,
    required this.hasTerminal,
    required this.supportsCli,
    required this.onRetryTranscript,
    required this.onOpenCli,
  });

  final ProviderVisualSpec spec;
  final CollaborationAgent? agent;
  final AgentConversation conversation;
  final String hostKey;
  final String tabKey;
  final AsyncValue<List<CollaborationItem>>? transcriptAsync;
  final bool hasTerminal;
  final bool supportsCli;
  final VoidCallback? onRetryTranscript;
  final VoidCallback? onOpenCli;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final async = transcriptAsync;
    final items = async?.value;

    if (async != null && async.isLoading && items == null) {
      return Center(
        child: SizedBox.square(
          dimension: 22,
          child: CircularProgressIndicator(strokeWidth: 2, color: colors.primary),
        ),
      );
    }

    if (async != null && async.hasError && items == null) {
      final info = _describeError(l10n, async.error!, isResume: false);
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpace.xxl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(info.icon, size: 28, color: dsh.danger),
              const SizedBox(height: 10),
              Text(
                info.isSpecialized ? info.title : l10n.collabTranscriptLoadFailed,
                textAlign: TextAlign.center,
                style: theme.textTheme.titleSmall?.copyWith(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: colors.onSurface,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                info.detail,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  if (onRetryTranscript != null)
                    OutlinedButton(
                      key: AgentConversationView.retryTranscriptKey,
                      onPressed: onRetryTranscript,
                      child: Text(l10n.commonRetry),
                    ),
                  if (hasTerminal && supportsCli && onOpenCli != null)
                    FilledButton(
                      key: AgentConversationView.openCliButtonKey,
                      onPressed: onOpenCli,
                      child: Text(l10n.collabOpenLiveTerminal),
                    ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    if (items == null || items.isEmpty) {
      final lastMessage = _nonEmpty(conversation.lastMessage);
      return SingleChildScrollView(
        key: PageStorageKey<String>('agent-conv-scroll:$hostKey:$tabKey'),
        padding: const EdgeInsets.fromLTRB(AppSpace.gutter, AppSpace.xl, AppSpace.gutter, AppSpace.xl),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (lastMessage != null)
              ProviderTranscriptItemView(
                spec: spec,
                agent: agent,
                item: CollaborationItem(
                  id: 'last-message-${conversation.id}',
                  kind: 'assistant',
                  title: '',
                  text: lastMessage,
                ),
                stepNumber: 1,
                isLast: true,
                errorFallbackLabel: l10n.agentConvTranscriptError,
                streamFallbackLabel: l10n.agentConvTranscriptStream,
              )
            else
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpace.xxl),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      hasTerminal ? l10n.agentConvNoMessagesYet : l10n.agentConvHistoricReadOnlyHint,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall?.copyWith(
                        height: 1.5,
                        color: dsh.textTertiary,
                      ),
                    ),
                    if (hasTerminal && supportsCli && onOpenCli != null) ...[
                      const SizedBox(height: AppSpace.md),
                      TextButton.icon(
                        key: AgentConversationView.openCliButtonKey,
                        onPressed: onOpenCli,
                        icon: Icon(AppIcons.terminal, size: 15, color: colors.primary),
                        label: Text(l10n.collabOpenLiveTerminal),
                      ),
                    ],
                  ],
                ),
              ),
          ],
        ),
      );
    }

    return KeyedSubtree(
      key: AgentConversationView.transcriptListKey(spec.agentId),
      child: ListView.builder(
        key: PageStorageKey<String>('agent-conv-scroll:$hostKey:$tabKey'),
        padding: const EdgeInsets.fromLTRB(AppSpace.gutter, AppSpace.md, AppSpace.gutter, AppSpace.lg),
        itemCount: items.length,
        itemBuilder: (context, index) {
          final item = items[index];
          return Padding(
            key: ValueKey<String>('agent-conv-item-${item.id}'),
            padding: const EdgeInsets.only(bottom: 10),
            child: ProviderTranscriptItemView(
              spec: spec,
              agent: agent,
              item: item,
              stepNumber: index + 1,
              isLast: index == items.length - 1,
              errorFallbackLabel: l10n.agentConvTranscriptError,
              streamFallbackLabel: l10n.agentConvTranscriptStream,
            ),
          );
        },
      ),
    );
  }
}

class _HistoricResumeFooter extends StatelessWidget {
  const _HistoricResumeFooter({
    required this.canResume,
    required this.resuming,
    required this.onResume,
  });

  final bool canResume;
  final bool resuming;
  final VoidCallback? onResume;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final bottom = MediaQuery.paddingOf(context).bottom;
    return Padding(
      key: AgentConversationView.historicNoticeKey,
      padding: EdgeInsets.fromLTRB(AppSpace.floatInset, AppSpace.xs, AppSpace.floatInset, AppSpace.sm + bottom),
      child: GlassSurface(
        tier: GlassTier.chrome,
        borderRadius: AppShape.radiusXl,
        padding: const EdgeInsets.symmetric(horizontal: AppSpace.lg, vertical: 10),
        child: Row(
          children: [
            Icon(AppIcons.history, size: 17, color: dsh.textTertiary),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                resuming
                    ? l10n.agentConvResumingSession
                    : (canResume ? l10n.agentConvHistoricReadOnlyHint : l10n.agentConvHistoricNoResumeHint),
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  height: 1.4,
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
            if (canResume && onResume != null) ...[
              const SizedBox(width: AppSpace.md),
              FilledButton(
                key: AgentConversationView.resumeButtonKey,
                onPressed: resuming ? null : onResume,
                style: FilledButton.styleFrom(
                  backgroundColor: colors.primary,
                  foregroundColor: colors.onPrimary,
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  minimumSize: const Size(0, 36),
                  shape: const StadiumBorder(),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: resuming
                    ? SizedBox.square(
                        dimension: 15,
                        child: CircularProgressIndicator(strokeWidth: 1.8, color: colors.onPrimary),
                      )
                    : Text(
                        l10n.agentConvResumeAction,
                        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                      ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

// ── CLI surface pane (zero overlays over live PTY output; retains terminalPalette) ─

class _CliSurfacePane extends StatelessWidget {
  const _CliSurfacePane({
    required this.spec,
    required this.agentId,
    required this.conversation,
    required this.terminalKey,
    required this.starting,
    required this.resuming,
    required this.tabError,
    required this.bottomPadding,
    required this.onRetryStart,
    this.onStartNewAttempt,
    required this.onResume,
  });

  final ProviderVisualSpec spec;
  final String agentId;
  final AgentConversation? conversation;
  final TaskTerminalKey? terminalKey;
  final bool starting;
  final bool resuming;
  final ({Object error, bool isResume})? tabError;
  final double bottomPadding;
  final VoidCallback onRetryStart;
  final VoidCallback? onStartNewAttempt;
  final VoidCallback? onResume;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final palette = spec.terminalPalette;
    final providerName = agentDisplayName(agentId, l10n);

    // Live (or attached) terminal renders verbatim with ZERO overlays changing output.
    if (terminalKey != null) {
      return Padding(
        padding: EdgeInsets.fromLTRB(12, 10, 12, 10 + bottomPadding),
        child: CollaborationTerminalView(
          leadId: terminalKey!.leadId,
          terminalId: terminalKey!.terminalId,
          spec: spec,
          active: true,
        ),
      );
    }

    Widget shellBody;
    if (starting || resuming) {
      shellBody = Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox.square(
                dimension: 22,
                child: CircularProgressIndicator(strokeWidth: 2, color: palette.cursor),
              ),
              const SizedBox(height: 12),
              Text(
                resuming ? l10n.agentConvResumingSession : l10n.agentConvStartingCli(providerName),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: palette.foreground),
              ),
            ],
          ),
        ),
      );
    } else if (tabError != null) {
      final info = _describeError(l10n, tabError!.error, isResume: tabError!.isResume);
      shellBody = Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            key: AgentConversationView.errorBannerKey,
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(info.icon, size: 28, color: palette.ansi[1]),
              const SizedBox(height: 12),
              Text(
                info.title,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: palette.foreground),
              ),
              const SizedBox(height: 6),
              Text(
                info.detail,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12.5, height: 1.45, color: palette.muted),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  FilledButton(
                    key: AgentConversationView.errorRetryButtonKey,
                    onPressed: tabError!.isResume ? onResume : onRetryStart,
                    child: Text(l10n.commonRetry),
                  ),
                  if (onStartNewAttempt != null)
                    OutlinedButton(
                      key: AgentConversationView.errorNewAttemptButtonKey,
                      onPressed: onStartNewAttempt,
                      child: Text(l10n.agentConvStartNewConversation),
                    ),
                ],
              ),
            ],
          ),
        ),
      );
    } else if (conversation != null) {
      shellBody = Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(AppIcons.terminal, size: 28, color: palette.muted),
              const SizedBox(height: 12),
              Text(
                conversation!.canResume ? l10n.agentConvHistoricCliHint : l10n.agentConvHistoricNoResumeHint,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13.5, height: 1.5, color: palette.foreground),
              ),
              if (conversation!.canResume && onResume != null) ...[
                const SizedBox(height: 14),
                FilledButton.icon(
                  key: AgentConversationView.resumeButtonKey,
                  onPressed: onResume,
                  icon: const Icon(AppIcons.terminal, size: 15),
                  label: Text(l10n.agentConvResumeInCli),
                ),
              ],
            ],
          ),
        ),
      );
    } else {
      shellBody = Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(AppIcons.terminal, size: 28, color: palette.muted),
              const SizedBox(height: 12),
              Text(
                l10n.agentConvStartingCli(providerName),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: palette.foreground),
              ),
              const SizedBox(height: 12),
              OutlinedButton(
                onPressed: onRetryStart,
                child: Text(l10n.commonRetry),
              ),
            ],
          ),
        ),
      );
    }

    return Padding(
      padding: EdgeInsets.fromLTRB(12, 10, 12, 10 + bottomPadding),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: palette.background,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: palette.hairline, width: 0.75),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(14),
          child: Material(type: MaterialType.transparency, child: shellBody),
        ),
      ),
    );
  }
}

// ── Error banner & helpers ───────────────────────────────────────────────────

class _ProviderErrorBanner extends StatelessWidget {
  const _ProviderErrorBanner({
    required this.error,
    required this.isResume,
    this.onRetry,
    this.onStartNewAttempt,
  });

  final Object error;
  final bool isResume;
  final VoidCallback? onRetry;
  final VoidCallback? onStartNewAttempt;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final info = _describeError(l10n, error, isResume: isResume);
    return Container(
      key: AgentConversationView.errorBannerKey,
      margin: const EdgeInsets.fromLTRB(AppSpace.gutter, AppSpace.sm, AppSpace.gutter, 0),
      padding: const EdgeInsets.symmetric(horizontal: AppSpace.md, vertical: 10),
      decoration: BoxDecoration(
        color: dsh.dangerContainer,
        borderRadius: AppShape.radiusMd,
        border: Border.all(color: dsh.danger.withValues(alpha: 0.35), width: 0.9),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(info.icon, size: 16, color: dsh.danger),
              ),
              const SizedBox(width: AppSpace.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      info.title,
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: dsh.onDangerContainer,
                      ),
                    ),
                    const SizedBox(height: 2),
                    SelectableText(
                      info.detail,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontSize: 12.5,
                        height: 1.4,
                        color: colors.onSurface,
                      ),
                    ),
                  ],
                ),
              ),
              if (onRetry != null && onStartNewAttempt == null) ...[
                const SizedBox(width: AppSpace.sm),
                TextButton(
                  key: AgentConversationView.errorRetryButtonKey,
                  onPressed: onRetry,
                  style: TextButton.styleFrom(
                    foregroundColor: dsh.danger,
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    minimumSize: const Size(0, 30),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: Text(l10n.commonRetry, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                ),
              ],
            ],
          ),
          if (onStartNewAttempt != null) ...[
            const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.only(left: 24),
              child: Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  if (onRetry != null)
                    TextButton(
                      key: AgentConversationView.errorRetryButtonKey,
                      onPressed: onRetry,
                      style: TextButton.styleFrom(
                        foregroundColor: dsh.danger,
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        minimumSize: const Size(0, 30),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: Text(l10n.commonRetry, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                    ),
                  OutlinedButton(
                    key: AgentConversationView.errorNewAttemptButtonKey,
                    onPressed: onStartNewAttempt,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: dsh.danger,
                      side: BorderSide(color: dsh.danger.withValues(alpha: 0.45)),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      minimumSize: const Size(0, 30),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: Text(
                      l10n.agentConvStartNewConversation,
                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

bool _canStartNewAttempt(Object error, {required bool isResume}) {
  if (isResume || error is! DshRemoteException) return false;
  final code = error.code.toLowerCase().trim();
  return code == 'resume-unavailable' || code == 'request-conflict';
}

({String title, String detail, IconData icon, bool isSpecialized}) _describeError(
  L10n l10n,
  Object error, {
  required bool isResume,
}) {
  final detail = providerErrorText(error);
  if (error is DshRemoteException) {
    final code = error.code.toLowerCase().trim();
    if (_isCliMissingCode(code)) {
      return (
        title: l10n.agentConvErrorCliMissingTitle,
        detail: detail,
        icon: AppIcons.unsupported,
        isSpecialized: true,
      );
    }
    if (_isLoginRequiredCode(code)) {
      return (
        title: l10n.agentConvErrorLoginRequiredTitle,
        detail: detail,
        icon: AppIcons.noApiKey,
        isSpecialized: true,
      );
    }
    if (_isRateLimitCode(code)) {
      return (
        title: l10n.agentConvErrorRateLimitTitle,
        detail: detail,
        icon: AppIcons.warning,
        isSpecialized: true,
      );
    }
  }
  return (
    title: isResume ? l10n.agentConvErrorResumeFailedTitle : l10n.agentConvErrorStartFailedTitle,
    detail: detail,
    icon: AppIcons.error,
    isSpecialized: false,
  );
}

bool _isCliMissingCode(String code) =>
    code == 'cli-not-found' ||
    code == 'cli_not_found' ||
    code == 'missing-cli' ||
    code == 'missing_cli' ||
    code == 'binary-not-found' ||
    code == 'command-not-found' ||
    code == 'agent-unavailable' ||
    code == 'cli-unavailable' ||
    code == 'enoent' ||
    (code.contains('cli') && (code.contains('missing') || code.contains('not-found') || code.contains('unavailable')));

bool _isLoginRequiredCode(String code) =>
    code == 'auth-required' ||
    code == 'auth_required' ||
    code == 'login-required' ||
    code == 'login_required' ||
    code == 'not-authenticated' ||
    code == 'unauthenticated' ||
    code == 'unauthorized' ||
    code == 'not-logged-in' ||
    code.contains('auth') ||
    code.contains('login');

bool _isRateLimitCode(String code) =>
    code == 'rate-limited' ||
    code == 'rate_limited' ||
    code == 'rate-limit' ||
    code == 'rate_limit' ||
    code == 'quota-exceeded' ||
    code == 'quota_exceeded' ||
    code == 'limit-reached' ||
    code == 'too-many-requests' ||
    code == '429' ||
    code.contains('rate') ||
    code.contains('quota') ||
    code.contains('limit');

TaskTerminalKey? _terminalKeyFor(AgentConversation? conversation) {
  if (conversation == null) return null;
  final leadId = _nonEmpty(conversation.ownerSessionId) ?? _nonEmpty(conversation.leadId);
  final terminalId = _nonEmpty(conversation.terminalId);
  if (leadId == null || terminalId == null) return null;
  return (leadId: leadId, terminalId: terminalId);
}

String _resolveHeaderTitle({
  required L10n l10n,
  required AgentConversationTab tab,
  required AgentConversation? conversation,
  required AgentConversation? hostRow,
  required Map<String, String> knownTitles,
}) {
  final providerName = agentDisplayName(tab.agent, l10n);
  if (conversation == null) {
    return _nonEmpty(tab.displayName) ?? providerName;
  }
  final liveConv = hostRow ?? conversation;
  final known = _nonEmpty(knownTitles[conversation.id]);
  if (known != null && known != liveConv.title.trim()) {
    return known;
  }
  final hostCustom = _nonEmpty(hostRow?.customTitle);
  if (hostCustom != null) return hostCustom;
  final tabCustom = _nonEmpty(conversation.customTitle);
  if (tabCustom != null) return tabCustom;
  return agentConversationDisplayTitle(
    agent: tab.agent,
    conversation: liveConv,
    titleOverride: known,
    l10n: l10n,
  );
}

String? _nonEmpty(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  return trimmed.isEmpty ? null : trimmed;
}

String? _basename(String? path) {
  final clean = _nonEmpty(path);
  if (clean == null) return null;
  final parts = clean.split(RegExp(r'[/\\]+')).where((p) => p.isNotEmpty).toList();
  return parts.isEmpty ? clean : parts.last;
}

StatusTone _statusTone(String status) => switch (status) {
  'running' || 'active' || 'live' => StatusTone.busy,
  'completed' || 'done' || 'idle' => StatusTone.ok,
  'failed' || 'error' => StatusTone.error,
  'cancelled' || 'canceled' || 'stopped' || 'historic' || 'archived' || 'draft' => StatusTone.idle,
  _ => StatusTone.warn,
};

String _statusLabel(L10n l10n, String status) => switch (status) {
  'draft' => l10n.agentConvStatusDraft,
  'running' || 'active' || 'live' => l10n.collabStatusRunning,
  'idle' => l10n.agentConvStatusIdle,
  'stopped' => l10n.agentConvStatusStopped,
  'historic' || 'archived' => l10n.agentConvStatusHistoric,
  'completed' || 'done' => l10n.collabStatusCompleted,
  'failed' || 'error' => l10n.collabStatusFailed,
  'cancelled' || 'canceled' => l10n.collabStatusCancelled,
  _ => l10n.collabStatusPending,
};

String _draftComposerHint(L10n l10n, CollaborationAgent? agent, String agentId) => switch (agent) {
  CollaborationAgent.claude => l10n.agentConvComposerDraftClaudeHint,
  CollaborationAgent.codex => l10n.agentConvComposerDraftCodexHint,
  CollaborationAgent.antigravity => l10n.agentConvComposerDraftAntigravityHint,
  _ => l10n.agentConvComposerDraftGenericHint(agentDisplayName(agentId, l10n)),
};

String _liveComposerHint(L10n l10n, CollaborationAgent? agent, TaskTerminalState? state) {
  if (state == null) return l10n.collabComposerUnavailableHint;
  if (state.phase == TerminalPhase.ended || state.phase == TerminalPhase.missing) {
    return l10n.collabComposerEndedHint;
  }
  if (!state.canType) return l10n.collabComposerReadOnlyHint;
  return switch (agent) {
    CollaborationAgent.claude => l10n.collabComposerClaudeHint,
    CollaborationAgent.codex => l10n.collabComposerCodexHint,
    CollaborationAgent.antigravity => l10n.collabComposerAntigravityHint,
    _ => l10n.collabComposerGenericHint,
  };
}
