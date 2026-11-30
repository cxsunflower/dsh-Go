import 'dart:async';

import 'package:dsh_app/state/agent_activity_history.dart';
import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/drawer_view_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/session_attention_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/shell/drawer/agent_activity_view.dart';
import 'package:dsh_app/ui/shell/drawer/agent_sidebar_widgets.dart';
import 'package:dsh_app/ui/shell/drawer/native_conversation_actions.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';
import 'support.dart';

class _FakeActivityBackend implements AgentConversationBackend {
  _FakeActivityBackend({
    List<AgentConversation> historyRows = const [],
    this.failHistory = false,
    this.page,
  }) : historyRows = List<AgentConversation>.of(historyRows);

  static const List<AgentConversationAgent> _agents = [
    AgentConversationAgent(id: 'dsh', chat: true, cli: false),
    AgentConversationAgent(id: 'claude', models: ['sonnet'], chat: true, cli: true),
    AgentConversationAgent(id: 'codex', models: ['gpt-5'], chat: true, cli: true),
    AgentConversationAgent(id: 'antigravity', models: ['gemini'], chat: true, cli: true),
  ];

  List<AgentConversation> historyRows;
  bool failHistory;
  final Future<AgentConversationPage> Function(AgentHistoryQuery query)? page;
  int historyCalls = 0;

  @override
  Future<List<AgentConversationAgent>?> catalog() async => _agents;

  @override
  Future<bool> supportsManagement() async => true;

  @override
  Future<AgentConversationPage> history(AgentHistoryQuery query) async {
    historyCalls++;
    if (failHistory) {
      throw const DshRemoteException('history-unavailable', 'Failed to read host activity');
    }
    if (page case final getPage?) return getPage(query);
    return AgentConversationPage(
      conversations: [
        for (final row in historyRows)
          if ((query.cwd == null || row.cwd == query.cwd) &&
              (query.agent == null || row.agent == query.agent) &&
              row.title.contains(query.query ?? ''))
            row,
      ],
    );
  }

  @override
  Future<AgentConversation> create({
    required String requestId,
    required String agent,
    String? cwd,
    String? workspaceId,
    String? model,
    String surface = 'chat',
    String? prompt,
  }) => throw UnimplementedError();

  @override
  Future<AgentConversation> resume(
    String id, {
    required String requestId,
    String surface = 'chat',
    bool restart = false,
  }) => throw UnimplementedError();

  @override
  Future<AgentConversation> update(
    String id, {
    required String requestId,
    String? title,
    bool? pinned,
    bool? archived,
  }) async => AgentConversation(
    id: id,
    agent: 'codex',
    title: title ?? 'Updated',
    customTitle: title,
    cwd: '/repo/app',
    status: 'waiting',
    updatedAt: DateTime.utc(2026, 11, 22, 9, 5),
    pinned: pinned ?? false,
    archived: archived ?? false,
  );

  @override
  Future<String> renameNativeSession(String sessionId, String title) async => title;

  @override
  Future<void> delete(String id, {required String requestId}) => throw UnimplementedError();

  @override
  Future<List<CollaborationItem>> transcript(String id) async => const [];
}

class _MutableSessions extends SessionsController {
  _MutableSessions(this.current);

  List<SessionSummary> current;
  int refreshCalls = 0;

  @override
  Future<List<SessionSummary>> build() async => current;

  @override
  List<SessionSummary> get allSessions => current;

  void updateSessions(List<SessionSummary> next) {
    current = next;
    state = AsyncData(next);
  }

  @override
  Future<void> refresh() async {
    refreshCalls++;
    state = AsyncData(current);
  }
}

class _MutablePending extends PendingInteractionsController {
  _MutablePending(this.current);

  Map<String, PendingKind> current;

  @override
  Map<String, PendingKind> build() => current;

  void setPending(Map<String, PendingKind> next) {
    current = next;
    state = next;
  }
}

class _FixedWorkspaces extends WorkspacesController {
  _FixedWorkspaces(this.initial);
  final WorkspacesState initial;

  @override
  WorkspacesState build() => initial;
}

class _ThrowingOpenWorkbench extends AgentWorkbenchController {
  @override
  String open(AgentConversation conversation, {String surface = 'chat'}) {
    throw const DshClosedException('Conversation history owner changed');
  }
}

SessionSummary _nativeSession(
  String id,
  String title,
  DateTime updatedAt, {
  bool running = false,
  String cwd = '/repo/app',
}) => SessionSummary(
  sessionId: id,
  updatedAt: updatedAt,
  running: running,
  blank: false,
  agentAvailable: running,
  cwd: cwd,
  projections: SessionProjections(1, {'title': title}),
);

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
  await tester.pump(const Duration(milliseconds: 100));
}

void main() {
  final baseTime = DateTime.utc(2026, 11, 22, 9, 0);

  AgentConversation external(int index, {bool waiting = false}) => AgentConversation(
    id: 'ext-$index', agent: 'codex', cwd: '/project', title: 'Conversation $index',
    updatedAt: baseTime, status: waiting ? 'waiting' : 'idle',
  );

  Future<ProviderContainer> activity(WidgetTester tester, AgentConversationBackend backend) async {
    SharedPreferences.setMockInitialValues({});
    usePhoneSurface(tester);
    await tester.pumpWidget(goldenApp(
      brightness: Brightness.light,
      home: Scaffold(body: AgentActivityView(onClose: () {}, now: baseTime)),
      overrides: [
        sessionsProvider.overrideWith(() => FakeSessions(const [])),
        pendingInteractionsProvider.overrideWith(() => FixedPending(const {})),
        currentSessionProvider.overrideWith(() => FakeCurrentSession(null)),
        agentConversationBackendProvider.overrideWithValue(backend),
      ],
    ));
    await _settle(tester);
    return ProviderScope.containerOf(tester.element(find.byType(AgentActivityView)));
  }

  testWidgets('activity publishes all pages together and retains the last complete list on a failed continuation', (tester) async {
    var continuation = Completer<AgentConversationPage>();
    final requests = <String?>[];
    final first = List.generate(50, (index) => external(index, waiting: index == 0));
    final backend = _FakeActivityBackend(page: (query) async {
      requests.add(query.cursor);
      return query.cursor == null ? AgentConversationPage(conversations: first, nextCursor: 'page2') : continuation.future;
    });
    final container = await activity(tester, backend);
    expect(requests, [null, 'page2']);
    expect(container.read(agentActivityCountProvider), 0);
    continuation.complete(AgentConversationPage(conversations: [first.first, external(50, waiting: true)]));
    await _settle(tester);
    expect(container.read(agentActivityHistoryProvider).requireValue, hasLength(51));
    expect(container.read(agentActivityCountProvider), 2);
    expect(find.byKey(AgentActivityView.rowKey('ext-50')), findsOneWidget);

    continuation = Completer();
    container.invalidate(agentConversationHistoryProvider);
    await _settle(tester);
    continuation.completeError(const DshRemoteException('history-unavailable', 'Failed to read page 2'));
    await _settle(tester);
    expect(container.read(agentActivityCountProvider), 2);
    expect(find.byKey(AgentActivityView.rowKey('ext-50')), findsOneWidget);
    expect(find.byKey(AgentActivityView.errorKey), findsOneWidget);
    continuation = Completer()..complete(const AgentConversationPage(conversations: []));
    await tester.tap(find.text('重试'));
    await _settle(tester);
    expect(requests, [null, 'page2', null, 'page2', null, 'page2']);
    expect(container.read(agentActivityCountProvider), 1);
    expect(find.byKey(AgentActivityView.errorKey), findsNothing);
  });

  testWidgets('an old host continuation cannot publish after a switch', (tester) async {
    final oldPage = Completer<AgentConversationPage>();
    var switched = false;
    final backend = _FakeActivityBackend(page: (query) async {
      if (query.cursor != null) return oldPage.future;
      return switched
          ? AgentConversationPage(conversations: [external(2, waiting: true)])
          : AgentConversationPage(conversations: [external(1, waiting: true)], nextCursor: 'old-host');
    });
    final container = await activity(tester, backend);
    switched = true;
    container.read(activeHostProvider.notifier).select(const HostRef.ssh('replacement'));
    await _settle(tester);
    oldPage.complete(AgentConversationPage(conversations: [external(3, waiting: true)]));
    await _settle(tester);
    expect(container.read(agentActivityHistoryProvider).requireValue.map((row) => row.id), ['ext-2']);
    expect(container.read(agentActivityCountProvider), 1);
    expect(find.byKey(AgentActivityView.rowKey('ext-3')), findsNothing);
  });

  testWidgets('activity polls only in foreground and coalesces refreshes while a continuation is pending', (tester) async {
    final gate = Completer<AgentConversationPage>();
    var rounds = 0;
    final backend = _FakeActivityBackend(page: (query) async {
      if (query.cursor != null) return gate.future;
      rounds++;
      return AgentConversationPage(conversations: [external(1)], nextCursor: rounds == 2 ? 'slow' : null);
    });
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final container = await activity(tester, backend);
    await tester.pump(const Duration(seconds: 31));
    await _settle(tester);
    expect(rounds, 2);
    await tester.pump(const Duration(seconds: 31));
    expect(rounds, 2);
    gate.complete(AgentConversationPage(conversations: [external(2, waiting: true)]));
    await _settle(tester);
    expect(container.read(agentActivityCountProvider), 1);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 65));
    expect(rounds, 2);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _settle(tester);
    expect(rounds, 3);
  });

  testWidgets(
    'deduplicates sessions that both need input and are unread, excludes running work and drafts from badge count, and lists priorities consistently',
    (tester) async {
      final t0 = baseTime;
      final t1 = baseTime.add(const Duration(minutes: 2));
      final t2 = baseTime.add(const Duration(minutes: 4));

      // Seed DrawerSeen baseline at t0 so any idle native session at t1/t2 (> t0) is unread.
      SharedPreferences.setMockInitialValues({
        DrawerSeenController.keyFor(HostRef.local):
            '{"baseline":${t0.millisecondsSinceEpoch},"seen":{}}',
        DrawerViewController.keyFor(HostRef.local):
            '{"folders":[{"id":"f-keep","name":"Core","sessions":["s-unread"]}],"sort":"activity"}',
      });
      usePhoneSurface(tester);

      final sessionsNotifier = _MutableSessions([
        // Both pending (approval) AND unread (updatedAt > baseline): must count ONCE, in Needs Input only.
        _nativeSession('s-both', 'Deploy approval & unread', t2),
        // Only unread: counts ONCE, in Unread.
        _nativeSession('s-unread', 'Finished migration report', t1),
        // Only running: NOT counted in badge, listed under Running context.
        _nativeSession('s-running', 'Index build in progress', t2, running: true),
        // Idle and seen (at baseline t0): neither counted nor listed.
        _nativeSession('s-seen', 'Old seen conversation', t0),
        // Reserved internal owner session: must NEVER be counted or listed even if marked running/pending.
        _nativeSession('dsh-go-agent-owner-9999', 'Hidden internal owner', t2, running: true),
      ]);

      final pendingNotifier = _MutablePending({
        's-both': PendingKind.approval,
        'dsh-go-agent-owner-9999': PendingKind.question,
      });

      final extWaitingBoth = AgentConversation(
        id: 'codex-waiting',
        agent: 'codex',
        title: 'Confirm schema diff',
        cwd: '/repo/app',
        status: 'waiting',
        updatedAt: t2,
      );
      final extUnreadInitial = AgentConversation(
        id: 'claude-unread',
        agent: 'claude',
        title: 'Auth audit complete',
        cwd: '/repo/app',
        status: 'completed',
        updatedAt: t0,
      );
      final extUnreadUpdated = AgentConversation(
        id: 'claude-unread',
        agent: 'claude',
        title: 'Auth audit complete',
        cwd: '/repo/app',
        status: 'completed',
        updatedAt: t1,
      );
      final extRunning = AgentConversation(
        id: 'ag-running',
        agent: 'antigravity',
        title: 'Test suite runner',
        cwd: '/repo/app',
        status: 'running',
        updatedAt: t1,
        leadId: 's-running',
      );
      // Stale tab says running, but authoritative host row says idle (and at baseline t0): must not show as running.
      final extStaleRunningTab = AgentConversation(
        id: 'claude-stale-run',
        agent: 'claude',
        title: 'Stale running tab',
        cwd: '/repo/app',
        status: 'running',
        updatedAt: t0,
      );
      final extAuthoritativeIdleHost = AgentConversation(
        id: 'claude-stale-run',
        agent: 'claude',
        title: 'Stale running tab',
        cwd: '/repo/app',
        status: 'idle',
        updatedAt: t0,
      );
      // Duplicate representation of native s-both in external history: must not double-count.
      final dshDuplicateRow = AgentConversation(
        id: 'dsh-s-both',
        agent: 'dsh',
        title: 'Deploy approval & unread',
        cwd: '/repo/app',
        status: 'waiting',
        updatedAt: t2,
        nativeId: 's-both',
      );

      final backend = _FakeActivityBackend(
        historyRows: [
          extWaitingBoth,
          extUnreadInitial,
          extRunning,
          extAuthoritativeIdleHost,
          dshDuplicateRow,
        ],
      );

      var closeCount = 0;
      await tester.pumpWidget(
        goldenApp(
          brightness: Brightness.light,
          home: Scaffold(
            body: AgentActivityView(
              onClose: () => closeCount++,
              now: t2,
            ),
          ),
          overrides: [
            sessionsProvider.overrideWith(() => sessionsNotifier),
            pendingInteractionsProvider.overrideWith(() => pendingNotifier),
            currentSessionProvider.overrideWith(() => FakeCurrentSession('s-seen')),
            agentConversationBackendProvider.overrideWithValue(backend),
            workspacesProvider.overrideWith(
              () => _FixedWorkspaces(
                const WorkspacesState(
                  status: WorkspacesStatus.ready,
                  workspaces: [
                    Workspace(
                      workspaceId: 'ws-app',
                      path: '/repo/app',
                      title: 'App Repo',
                      sessionIds: ['s-both', 's-unread', 's-running', 's-seen'],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
      await _settle(tester);

      final container = ProviderScope.containerOf(tester.element(find.byType(AgentActivityView)));
      final wb = container.read(agentWorkbenchProvider.notifier);

      // Open a tab for extWaitingBoth and extStaleRunningTab, plus an unsent draft, then return focus to native 's-seen'.
      wb.open(extWaitingBoth);
      wb.open(extStaleRunningTab);
      final draftKey = wb.newDraft(
        const AgentConversationAgent(id: 'codex', chat: true, cli: true),
        displayName: 'Preserved Draft',
      );
      wb.setDraft(draftKey, 'Do not lose this draft text');
      wb.showNative('s-seen');

      // Advance extUnread and extWaitingBoth timestamps so both become unread in agentSidebarSeenProvider.
      backend.historyRows = [
        AgentConversation(
          id: 'codex-waiting',
          agent: 'codex',
          title: 'Confirm schema diff',
          cwd: '/repo/app',
          status: 'waiting',
          updatedAt: t2.add(const Duration(minutes: 1)),
        ),
        extUnreadUpdated,
        extRunning,
        extAuthoritativeIdleHost,
        dshDuplicateRow,
      ];
      container.invalidate(agentConversationHistoryProvider);
      await _settle(tester);

      // Actionable sessions:
      // 1. 's-both' (native: pending approval + unread -> counted once)
      // 2. 'codex-waiting' (external: waiting + unread + open tab + history row -> counted once)
      // 3. 's-unread' (native: unread -> counted once)
      // 4. 'claude-unread' (external: unread -> counted once)
      // Running items ('s-running', 'ag-running'), stale running tab ('claude-stale-run'),
      // seen items ('s-seen'), drafts, and reserved owner sessions are NOT counted.
      expect(container.read(agentActivityCountProvider), 4);

      // Opening/viewing AgentActivityView must NOT mark any unread conversation as seen.
      expect(container.read(unreadSessionIdsProvider), containsAll(['s-both', 's-unread']));
      expect(container.read(agentSidebarSeenProvider).unread, containsAll(['codex-waiting', 'claude-unread']));
      expect(closeCount, 0);

      // Verify all three sections render in priority order: Needs input -> Unread -> Running.
      final needsHeader = find.byKey(AgentActivityView.needsInputSectionKey);
      final unreadHeader = find.byKey(AgentActivityView.unreadSectionKey);
      final runningHeader = find.byKey(AgentActivityView.runningSectionKey);
      expect(needsHeader, findsOneWidget);
      expect(unreadHeader, findsOneWidget);
      expect(runningHeader, findsOneWidget);
      expect(tester.getTopLeft(needsHeader).dy, lessThan(tester.getTopLeft(unreadHeader).dy));
      expect(tester.getTopLeft(unreadHeader).dy, lessThan(tester.getTopLeft(runningHeader).dy));

      // Verify each conversation appears at most once and excluded items never appear.
      expect(find.byKey(AgentActivityView.rowKey('s-both')), findsOneWidget);
      expect(find.byKey(AgentActivityView.rowKey('codex-waiting')), findsOneWidget);
      expect(find.byKey(AgentActivityView.rowKey('s-unread')), findsOneWidget);
      expect(find.byKey(AgentActivityView.rowKey('claude-unread')), findsOneWidget);
      expect(find.byKey(AgentActivityView.rowKey('s-running')), findsOneWidget);
      expect(find.byKey(AgentActivityView.rowKey('ag-running')), findsOneWidget);
      expect(find.byKey(AgentActivityView.rowKey('s-seen')), findsNothing);
      expect(find.byKey(AgentActivityView.rowKey('claude-stale-run')), findsNothing);
      expect(find.byKey(AgentActivityView.rowKey('dsh-s-both')), findsNothing);
      expect(find.byKey(AgentActivityView.rowKey('dsh-go-agent-owner-9999')), findsNothing);
      expect(find.text('Preserved Draft'), findsNothing);

      // Preserve existing drawer folders and drafts untouched.
      await container.read(drawerViewProvider.notifier).ready();
      expect(container.read(drawerViewProvider).folders.map((f) => f.name), ['Core']);
      expect(
        container.read(agentWorkbenchProvider).tabs.any((t) => t.key == draftKey && t.draft == 'Do not lose this draft text'),
        isTrue,
      );
    },
  );

  testWidgets(
    'tapping unread native and external rows navigates to the target conversation, marks it seen, updates badge count, and closes drawer',
    (tester) async {
      final t0 = baseTime;
      final t1 = baseTime.add(const Duration(minutes: 3));

      SharedPreferences.setMockInitialValues({
        DrawerSeenController.keyFor(HostRef.local):
            '{"baseline":${t0.millisecondsSinceEpoch},"seen":{}}',
      });
      usePhoneSurface(tester);

      final sessionsNotifier = _MutableSessions([
        _nativeSession('s-active', 'Current chat', t0),
        _nativeSession('s-unread-native', 'Native unread reply', t1),
      ]);

      final extInitial = AgentConversation(
        id: 'ext-unread-1',
        agent: 'claude',
        title: 'Claude finished task',
        cwd: '/repo/app',
        status: 'completed',
        updatedAt: t0,
      );
      final extUpdated = AgentConversation(
        id: 'ext-unread-1',
        agent: 'claude',
        title: 'Claude finished task',
        cwd: '/repo/app',
        status: 'completed',
        updatedAt: t1,
      );

      final backend = _FakeActivityBackend(historyRows: [extInitial]);
      var closeCount = 0;

      await tester.pumpWidget(
        goldenApp(
          brightness: Brightness.light,
          home: Scaffold(
            body: AgentActivityView(
              onClose: () => closeCount++,
              now: t1,
            ),
          ),
          overrides: [
            sessionsProvider.overrideWith(() => sessionsNotifier),
            pendingInteractionsProvider.overrideWith(() => FixedPending(const {})),
            currentSessionProvider.overrideWith(() => FakeCurrentSession('s-active')),
            agentConversationBackendProvider.overrideWithValue(backend),
          ],
        ),
      );
      await _settle(tester);

      final container = ProviderScope.containerOf(tester.element(find.byType(AgentActivityView)));

      // Advance external conversation timestamp to mark it unread.
      backend.historyRows = [extUpdated];
      container.invalidate(agentConversationHistoryProvider);
      await _settle(tester);

      // Badge counts 2 actionable conversations: 1 unread native + 1 unread external.
      expect(container.read(agentActivityCountProvider), 2);
      expect(find.byKey(AgentActivityView.rowKey('s-unread-native')), findsOneWidget);
      expect(find.byKey(AgentActivityView.rowKey('ext-unread-1')), findsOneWidget);

      // Tap unread native conversation -> selects 's-unread-native', marks seen, decrements badge to 1, calls onClose.
      await tester.tap(find.byKey(AgentActivityView.rowKey('s-unread-native')));
      await _settle(tester);

      expect(container.read(currentSessionProvider), 's-unread-native');
      expect(container.read(unreadSessionIdsProvider), isNot(contains('s-unread-native')));
      expect(container.read(agentActivityCountProvider), 1);
      expect(closeCount, 1);

      // Tap unread external conversation -> opens 'ext-unread-1' in workbench, marks seen, decrements badge to 0, calls onClose.
      await tester.tap(find.byKey(AgentActivityView.rowKey('ext-unread-1')));
      await _settle(tester);

      expect(container.read(agentWorkbenchProvider).activeTab?.conversation?.id, 'ext-unread-1');
      expect(container.read(agentSidebarSeenProvider).unread, isNot(contains('ext-unread-1')));
      expect(container.read(agentActivityCountProvider), 0);
      expect(closeCount, 2);
      expect(find.byKey(AgentActivityView.emptyKey), findsOneWidget);
    },
  );

  testWidgets(
    'handles empty, offline, error retry, owner-fenced closed transport, and host switching resets cleanly',
    (tester) async {
      final t0 = baseTime;
      final t1 = baseTime.add(const Duration(minutes: 5));

      SharedPreferences.setMockInitialValues({
        DrawerSeenController.keyFor(HostRef.local):
            '{"baseline":${t0.millisecondsSinceEpoch},"seen":{}}',
      });
      usePhoneSurface(tester);

      // 1. Offline state when no live connection and no backend.
      await tester.pumpWidget(
        KeyedSubtree(
          key: const ValueKey('offline-app'),
          child: goldenApp(
            brightness: Brightness.light,
            home: Scaffold(
              body: AgentActivityView(onClose: () {}, now: t1),
            ),
            overrides: [
              activeConnectionProvider.overrideWithValue(const AsyncData(null)),
              agentConversationBackendProvider.overrideWithValue(null),
            ],
          ),
        ),
      );
      await _settle(tester);
      var container = ProviderScope.containerOf(tester.element(find.byType(AgentActivityView)));
      expect(container.read(agentActivityCountProvider), 0);
      expect(find.byKey(AgentActivityView.offlineKey), findsOneWidget);

      // 2. Error state with retry recovery.
      final backend = _FakeActivityBackend(
        failHistory: true,
        historyRows: [
          AgentConversation(
            id: 'codex-err-recover',
            agent: 'codex',
            title: 'Recovered pending task',
            cwd: '/repo/app',
            status: 'waiting',
            updatedAt: t1,
          ),
        ],
      );
      final sessionsNotifier = _MutableSessions(const []);
      await tester.pumpWidget(
        KeyedSubtree(
          key: const ValueKey('online-app'),
          child: goldenApp(
            brightness: Brightness.light,
            home: Scaffold(
              body: AgentActivityView(onClose: () {}, now: t1),
            ),
            overrides: [
              sessionsProvider.overrideWith(() => sessionsNotifier),
              pendingInteractionsProvider.overrideWith(() => FixedPending(const {})),
              agentConversationBackendProvider.overrideWithValue(backend),
            ],
          ),
        ),
      );
      await _settle(tester);
      container = ProviderScope.containerOf(tester.element(find.byType(AgentActivityView)));
      expect(find.byKey(AgentActivityView.errorKey), findsOneWidget);
      expect(container.read(agentActivityCountProvider), 0);

      backend.failHistory = false;
      await tester.tap(find.text('重试'));
      await _settle(tester);
      expect(find.byKey(AgentActivityView.rowKey('codex-err-recover')), findsOneWidget);
      expect(container.read(agentActivityCountProvider), 1);

      // 3. Host switching resets external unread & activity state to the new host.
      final extUnread0 = AgentConversation(
        id: 'ext-host-local',
        agent: 'claude',
        title: 'Local host unread',
        cwd: '/repo/app',
        status: 'completed',
        updatedAt: t0,
      );
      final extUnread1 = AgentConversation(
        id: 'ext-host-local',
        agent: 'claude',
        title: 'Local host unread',
        cwd: '/repo/app',
        status: 'completed',
        updatedAt: t1,
      );
      backend.historyRows = [extUnread0];
      container.invalidate(agentConversationHistoryProvider);
      await _settle(tester);
      backend.historyRows = [extUnread1];
      container.invalidate(agentConversationHistoryProvider);
      await _settle(tester);
      expect(container.read(agentActivityCountProvider), 1);
      expect(find.byKey(AgentActivityView.rowKey('ext-host-local')), findsOneWidget);

      // Switch to SSH host with empty history -> badge resets to 0 and local row disappears.
      backend.historyRows = const [];
      container.read(activeHostProvider.notifier).select(const HostRef.ssh('remote-box'));
      await _settle(tester);
      expect(container.read(agentActivityCountProvider), 0);
      expect(find.byKey(AgentActivityView.rowKey('ext-host-local')), findsNothing);
      expect(find.byKey(AgentActivityView.emptyKey), findsOneWidget);
    },
  );

  testWidgets(
    'owner fence catches DshClosedException when opening a stale external row and shows a SnackBar without marking seen or closing',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      usePhoneSurface(tester);
      final backend = _FakeActivityBackend(
        historyRows: [
          AgentConversation(
            id: 'stale-row-1',
            agent: 'claude',
            title: 'Stale transport conversation',
            cwd: '/repo/app',
            status: 'waiting',
            updatedAt: baseTime,
          ),
        ],
      );
      var closed = 0;
      await tester.pumpWidget(
        goldenApp(
          brightness: Brightness.light,
          home: Scaffold(
            body: AgentActivityView(onClose: () => closed++, now: baseTime),
          ),
          overrides: [
            sessionsProvider.overrideWith(() => FakeSessions(const [])),
            pendingInteractionsProvider.overrideWith(() => FixedPending(const {})),
            currentSessionProvider.overrideWith(() => FakeCurrentSession(null)),
            agentConversationBackendProvider.overrideWithValue(backend),
            agentWorkbenchProvider.overrideWith(_ThrowingOpenWorkbench.new),
          ],
        ),
      );
      await _settle(tester);

      expect(find.byKey(AgentActivityView.rowKey('stale-row-1')), findsOneWidget);
      await tester.tap(find.byKey(AgentActivityView.rowKey('stale-row-1')));
      await _settle(tester);

      expect(tester.takeException(), isNull);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(closed, 0);
    },
  );

  testWidgets(
    '360dp narrow viewport renders accessible activity rows at 1.6x text scale in light and dark mode without overflow',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final t0 = baseTime;
      final t1 = baseTime.add(const Duration(minutes: 10));
      SharedPreferences.setMockInitialValues({
        DrawerSeenController.keyFor(HostRef.local):
            '{"baseline":${t0.millisecondsSinceEpoch},"seen":{}}',
      });

      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(360 * 2, 740 * 2);
      tester.view.padding = const FakeViewPadding(top: 24 * 2, bottom: 16 * 2);
      tester.view.viewPadding = const FakeViewPadding(top: 24 * 2, bottom: 16 * 2);
      addTearDown(tester.view.reset);

      final backend = _FakeActivityBackend(
        historyRows: [
          AgentConversation(
            id: 'ext-long-waiting',
            agent: 'antigravity',
            title: 'Very long external conversation title requiring plan approval on narrow 360dp screen',
            cwd: '/workspace/deeply/nested/repository/mobile-client',
            status: 'approval',
            updatedAt: t1,
            leadId: 's-lead-long',
          ),
        ],
      );

      for (final brightness in [Brightness.light, Brightness.dark]) {
        await tester.pumpWidget(
          goldenApp(
            brightness: brightness,
            home: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.6)),
                child: Scaffold(
                  body: SafeArea(
                    child: SizedBox(
                      width: 304,
                      child: AgentActivityView(onClose: () {}, now: t1),
                    ),
                  ),
                ),
              ),
            ),
            overrides: [
              sessionsProvider.overrideWith(
                () => FakeSessions([
                  _nativeSession(
                    's-lead-long',
                    'Lead orchestrator session with a very long title and pending plan review',
                    t1,
                    running: true,
                  ),
                  _nativeSession(
                    's-unread-long',
                    'Completed background analysis with unread results for narrow screen',
                    t1,
                  ),
                ]),
              ),
              pendingInteractionsProvider.overrideWith(
                () => FixedPending(const {'s-lead-long': PendingKind.plan}),
              ),
              currentSessionProvider.overrideWith(() => FakeCurrentSession(null)),
              agentConversationBackendProvider.overrideWithValue(backend),
            ],
          ),
        );
        await _settle(tester);

        expect(tester.takeException(), isNull);
        final leadRow = find.byKey(AgentActivityView.rowKey('s-lead-long'));
        final extRow = find.byKey(AgentActivityView.rowKey('ext-long-waiting'));
        final unreadRow = find.byKey(AgentActivityView.rowKey('s-unread-long'));
        expect(leadRow, findsOneWidget);
        expect(extRow, findsOneWidget);
        expect(unreadRow, findsOneWidget);

        expect(tester.getSize(leadRow).height, greaterThanOrEqualTo(48));
        expect(tester.getSize(extRow).height, greaterThanOrEqualTo(48));
        expect(tester.getSize(unreadRow).height, greaterThanOrEqualTo(48));

        final leadSemantics = tester.getSemantics(leadRow);
        expect(leadSemantics.label, contains('计划待审'));
        final extSemantics = tester.getSemantics(extRow);
        expect(extSemantics.label, contains('Antigravity'));
      }

      semantics.dispose();
    },
  );

  testWidgets(
    'long-press opens consistent native and external actions, excludes archived rows, and prioritizes explicit titles',
    (tester) async {
      final t0 = baseTime;
      final t1 = baseTime.add(const Duration(minutes: 4));
      SharedPreferences.setMockInitialValues({
        DrawerSeenController.keyFor(HostRef.local): '{"baseline":${t0.millisecondsSinceEpoch},"seen":{}}',
      });
      usePhoneSurface(tester);

      final backend = _FakeActivityBackend(
        historyRows: [
          AgentConversation(
            id: 'ext-act-1',
            agent: 'codex',
            title: 'Stale waiting title',
            customTitle: 'codex',
            cwd: '/repo/app',
            status: 'waiting',
            updatedAt: t1,
          ),
          AgentConversation(
            id: 'ext-archived-wait',
            agent: 'claude',
            title: 'Archived waiting row',
            cwd: '/repo/app',
            status: 'waiting',
            updatedAt: t1,
            archived: true,
          ),
        ],
      );

      await tester.pumpWidget(
        goldenApp(
          brightness: Brightness.light,
          home: Scaffold(body: AgentActivityView(onClose: () {}, now: t1)),
          overrides: [
            sessionsProvider.overrideWith(() => FakeSessions([_nativeSession('s-act-1', 'Native unread chat', t1)])),
            pendingInteractionsProvider.overrideWith(() => FixedPending(const {})),
            currentSessionProvider.overrideWith(() => FakeCurrentSession(null)),
            agentConversationBackendProvider.overrideWithValue(backend),
          ],
        ),
      );
      await _settle(tester);

      final container = ProviderScope.containerOf(tester.element(find.byType(AgentActivityView)));
      // Archived external row is excluded from list and badge count.
      expect(find.byKey(AgentActivityView.rowKey('ext-archived-wait')), findsNothing);
      expect(container.read(agentActivityCountProvider), 2);

      // Authoritative customTitle matching provider ID ('codex') beats stale history row title.
      expect(find.descendant(of: find.byKey(AgentActivityView.rowKey('ext-act-1')), matching: find.text('codex')), findsOneWidget);
      expect(find.text('Stale waiting title'), findsNothing);

      // Long-press native row opens shared native actions without multi-select.
      await tester.longPress(find.byKey(AgentActivityView.rowKey('s-act-1')));
      await tester.pumpAndSettle();
      expect(find.text('重命名'), findsOneWidget);
      expect(find.text('归档'), findsOneWidget);
      expect(find.text('多选'), findsNothing);
      Navigator.of(tester.element(find.text('重命名'))).pop();
      await tester.pumpAndSettle();

      // Long-press external row opens shared external actions.
      await tester.longPress(find.byKey(AgentActivityView.rowKey('ext-act-1')));
      await tester.pumpAndSettle();
      expect(find.text('删除对话'), findsOneWidget);
    },
  );

  testWidgets(
    'a DSH activity row whose native inventory row is missing explains itself instead of an empty action group',
    (tester) async {
      final t0 = baseTime;
      final t1 = baseTime.add(const Duration(minutes: 4));
      SharedPreferences.setMockInitialValues({
        DrawerSeenController.keyFor(HostRef.local): '{"baseline":${t0.millisecondsSinceEpoch},"seen":{}}',
      });
      usePhoneSurface(tester);

      // A host history row stamped `dsh` whose native id the inventory does not
      // list: it used to reach the external sheet, where every DSH mutation is
      // gated off, leaving a title over an empty group.
      final backend = _FakeActivityBackend(
        historyRows: [
          AgentConversation(
            id: 'dsh-act-gone',
            agent: 'dsh',
            title: 'QA DSH Control',
            cwd: '/repo/app',
            status: 'waiting',
            updatedAt: t1,
            nativeId: 'stale-native-not-listed',
          ),
        ],
      );

      await tester.pumpWidget(
        goldenApp(
          brightness: Brightness.light,
          home: Scaffold(body: AgentActivityView(onClose: () {}, now: t1)),
          overrides: [
            sessionsProvider.overrideWith(() => FakeSessions(const [])),
            pendingInteractionsProvider.overrideWith(() => FixedPending(const {})),
            currentSessionProvider.overrideWith(() => FakeCurrentSession(null)),
            agentConversationBackendProvider.overrideWithValue(backend),
          ],
        ),
      );
      await _settle(tester);

      final row = find.byKey(AgentActivityView.rowKey('dsh-act-gone'));
      expect(row, findsOneWidget);

      await tester.longPress(row);
      await tester.pumpAndSettle();

      expect(find.byKey(nativeConversationUnavailableKey('dsh-act-gone')), findsOneWidget);
      expect(find.byKey(nativeConversationRefreshKey('dsh-act-gone')), findsOneWidget);
      expect(find.text('删除对话'), findsNothing);
      expect(find.byKey(const ValueKey('mixed-agent-delete-confirmation')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
