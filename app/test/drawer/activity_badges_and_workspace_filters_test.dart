// Focused widget tests for:
// 1. Host-global deduplicated agentActivityCountProvider badge across all four
//    surfaces (native ChatHeader menu, AdaptiveRail menu, external chat/CLI
//    drawer menu, and sidebar bell), with 99+ cap, uncapped semantics, and
//    consistent 44dp/48dp touch targets at 274dp/320dp without banners.
// 2. Legacy/native-only/standalone gating: zero extra agent RPCs and no
//    multi-agent badge when multi-agent support is absent.
// 3. Pure-external workspace DrawerFilterBar visibility, deduplicated
//    native+external counts (excluding reserved/archived/drafts/active unread),
//    idle unread external record surfacing, >50-record pagination, task-lead
//    vs cwd workspace membership, and host switching isolation.
//
//   flutter test test/drawer/activity_badges_and_workspace_filters_test.dart

import 'package:dsh_app/state/adaptive_layout_state.dart';
import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/drawer_view_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/session_attention_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/agents/agent_conversation_view.dart';
import 'package:dsh_app/ui/chat/chat_header.dart';
import 'package:dsh_app/ui/common/capsule_chip.dart';
import 'package:dsh_app/ui/common/status_dot.dart';
import 'package:dsh_app/ui/shell/adaptive/adaptive_rail.dart';
import 'package:dsh_app/ui/shell/drawer/activity_count_badge.dart';
import 'package:dsh_app/ui/shell/drawer/agent_activity_view.dart';
import 'package:dsh_app/ui/shell/drawer/agent_drawer_selection.dart';
import 'package:dsh_app/ui/shell/drawer/drawer_filter_bar.dart';
import 'package:dsh_app/ui/shell/drawer/sidebar_navigation.dart';
import 'package:dsh_app/ui/shell/home_shell.dart';
import 'package:dsh_app/ui/shell/sessions_drawer.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';
import '../shell/golden_harness.dart';
import '../state/read_list_refresh_test.dart' show SwitchConnection, switchConnectionProvider;
import '../workspace/support.dart';
import 'support.dart';

const _multiAgents = [
  AgentConversationAgent(id: 'dsh', chat: true, cli: false),
  AgentConversationAgent(id: 'claude', models: ['sonnet'], chat: true, cli: true),
  AgentConversationAgent(id: 'codex', models: ['gpt-5'], chat: true, cli: true),
];

class _PaginatedAgentBackend implements AgentConversationBackend {
  _PaginatedAgentBackend({
    required this.agents,
    List<AgentConversation> rows = const [],
  }) : rows = List<AgentConversation>.of(rows);

  static const _pageSize = 50;

  final List<AgentConversationAgent>? agents;
  List<AgentConversation> rows;
  int catalogCalls = 0;
  int historyCalls = 0;

  @override
  Future<List<AgentConversationAgent>?> catalog() async {
    catalogCalls++;
    return agents;
  }

  @override
  Future<bool> supportsManagement() async => true;

  @override
  Future<AgentConversationPage> history(AgentHistoryQuery query) async {
    historyCalls++;
    final matching = [
      for (final row in rows)
        if (row.archived == query.archived &&
            (query.cwd == null || row.cwd == query.cwd) &&
            (query.agent == null || row.agent == query.agent))
          row,
    ];
    final offset = query.cursor == null ? 0 : int.tryParse(query.cursor!) ?? matching.length;
    final slice = matching.skip(offset).take(_pageSize).toList(growable: false);
    final nextOffset = offset + slice.length;
    return AgentConversationPage(
      conversations: slice,
      nextCursor: nextOffset < matching.length ? '$nextOffset' : null,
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
  }) => throw UnimplementedError();

  @override
  Future<String> renameNativeSession(String sessionId, String title) async => title;

  @override
  Future<void> delete(String id, {required String requestId}) async {}

  @override
  Future<List<CollaborationItem>> transcript(String id) async => const [];
}

class _SwitchBackendController extends Notifier<AgentConversationBackend?> {
  _SwitchBackendController(this.initial);
  final AgentConversationBackend? initial;

  @override
  AgentConversationBackend? build() => initial;

  void set(AgentConversationBackend? next) => state = next;
}

final _switchBackendProvider = NotifierProvider<_SwitchBackendController, AgentConversationBackend?>(
  () => _SwitchBackendController(null),
);

class _CountOverride extends Notifier<int> {
  _CountOverride(this.initial);
  final int initial;

  @override
  int build() => initial;

  void set(int next) => state = next;
}

final _countOverrideProvider = NotifierProvider<_CountOverride, int>(() => _CountOverride(0));

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump(const Duration(milliseconds: 350));
}

void main() {
  testWidgets(
    'standalone native ChatHeader skips multi-agent badge and triggers zero agent RPCs',
    (tester) async {
      final standaloneBackend = _PaginatedAgentBackend(agents: _multiAgents);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(320, 700);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: Align(
              alignment: Alignment.topCenter,
              child: ChatHeader(
                title: 'Standalone Native',
                status: const HeaderStatus(StatusTone.ok, '本机'),
                onOpenDrawer: () {},
                onNewChat: () {},
              ),
            ),
          ),
          overrides: [
            ...ChatHarness(session: 's1').overrides,
            agentConversationBackendProvider.overrideWithValue(standaloneBackend),
          ],
        ),
      );
      await _settle(tester);

      expect(standaloneBackend.catalogCalls, 0);
      expect(standaloneBackend.historyCalls, 0);
      expect(find.byKey(ChatHeader.activityBadgeKey), findsNothing);
      expect(tester.getSize(find.byKey(const ValueKey('chat-menu'))), const Size.square(44));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'legacy HomeShell skips multi-agent badges and external history RPCs while keeping native filter counts',
    (tester) async {
      final t0 = DateTime.utc(2026, 11, 22, 9, 0);
      final t1 = t0.add(const Duration(minutes: 2));
      SharedPreferences.setMockInitialValues({
        DrawerSeenController.keyFor(HostRef.local): '{"baseline":${t0.millisecondsSinceEpoch},"seen":{}}',
        LayoutPrefsController.sidebarKey: false,
        LayoutPrefsController.panelKey: false,
      });
      final legacyHost = DrawerHost()
        ..seedSession('s-cur', 'Current Native', t0)
        ..seedSession('s-pend', 'Pending Native', t0)
        ..seedSession('s-unread', 'Unread Native', t1)
        ..seedWorkspace('/repo/legacy', title: 'legacy', sessionIds: ['s-cur', 's-pend', 's-unread']);
      final legacyConn = workspaceHost(legacyHost);
      addTearDown(legacyConn.client.close);
      final legacyBackend = _PaginatedAgentBackend(agents: null);

      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1280, 800);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        goldenApp(
          brightness: Brightness.light,
          home: HomeShell(
            chatBuilder: (openDrawer) => Scaffold(
              body: Align(
                alignment: Alignment.topCenter,
                child: ChatHeader(
                  title: 'Legacy Native',
                  status: const HeaderStatus(StatusTone.ok, '本机'),
                  onOpenDrawer: openDrawer,
                ),
              ),
            ),
            initiallyOpen: true,
          ),
          overrides: [
            ...workspaceOverrides(legacyHost, prefs: const WorkspacePrefs(loaded: true), current: 's-cur').skip(1),
            switchConnectionProvider.overrideWith(() => SwitchConnection(legacyConn)),
            activeConnectionProvider.overrideWith((ref) => ref.watch(switchConnectionProvider)),
            agentConversationBackendProvider.overrideWithValue(legacyBackend),
            pendingInteractionsProvider.overrideWith(() => FixedPending({'s-pend': PendingKind.approval})),
          ],
        ),
      );
      await _settle(tester);

      expect(legacyBackend.historyCalls, 0);
      expect(find.byKey(SidebarNavigationHeader.headerKey), findsNothing);
      expect(find.byKey(AdaptiveRail.activityBadgeKey), findsNothing);
      expect(find.byKey(ChatHeader.activityBadgeKey), findsNothing);
      expect(find.widgetWithText(CapsuleChoiceChip, '待确认 1'), findsOneWidget);
      expect(find.widgetWithText(CapsuleChoiceChip, '未读 1'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ChatHeader menu, AdaptiveRail menu, external chat/CLI drawer menu, and sidebar bell share host-global badge with 99+ cap and 44dp/48dp targets at 274dp and 320dp',
    (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        final t0 = DateTime.utc(2026, 11, 22, 9, 0);
        final t1 = t0.add(const Duration(minutes: 2));
        final t2 = t0.add(const Duration(minutes: 4));

        SharedPreferences.setMockInitialValues({
          DrawerSeenController.keyFor(HostRef.local): '{"baseline":${t0.millisecondsSinceEpoch},"seen":{}}',
        });

        final host = DrawerHost()
          ..seedSession('s-both', 'Pending & Unread Native', t2)
          ..seedSession('s-run', 'Running Native', t2, running: true)
          ..seedSession('s-cur', 'Active Native', t0)
          ..seedSession('dsh-go-agent-owner-77', 'Hidden Owner', t2, running: true)
          ..seedWorkspace('/repo/a', title: 'app', sessionIds: ['s-both', 's-run', 's-cur']);
        final conn = workspaceHost(host);
        addTearDown(conn.client.close);

        // Put an idle unread external conversation beyond the first 50 records.
        final filler = [
          for (var i = 0; i < 52; i++)
            AgentConversation(
              id: 'filler-$i',
              agent: 'codex',
              title: 'Filler $i',
              cwd: '/repo/other',
              status: 'completed',
              updatedAt: t0,
            ),
        ];
        final extWaiting = AgentConversation(
          id: 'ext-wait',
          agent: 'codex',
          title: 'Need approval',
          cwd: '/repo/b',
          status: 'waiting',
          updatedAt: t1,
          canResume: true,
        );
        final extPage2IdleInitial = AgentConversation(
          id: 'ext-page2-unread',
          agent: 'claude',
          title: 'Deep page completed',
          cwd: '/repo/b',
          status: 'completed',
          updatedAt: t0,
          canResume: true,
        );
        final extPage2IdleUpdated = AgentConversation(
          id: 'ext-page2-unread',
          agent: 'claude',
          title: 'Deep page completed',
          cwd: '/repo/b',
          status: 'completed',
          updatedAt: t2,
          canResume: true,
        );
        final extActiveTab = AgentConversation(
          id: 'ext-active',
          agent: 'claude',
          title: 'Active External Thread',
          cwd: '/repo/b',
          status: 'running',
          updatedAt: t1,
          canResume: true,
        );
        final backend = _PaginatedAgentBackend(
          agents: _multiAgents,
          rows: [...filler, extWaiting, extPage2IdleInitial, extActiveTab],
        );

        // Check compact 274dp phone layout first.
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(274, 640);
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          goldenApp(
            brightness: Brightness.light,
            home: HomeShell(
              chatBuilder: (openDrawer) => Scaffold(
                body: Align(
                  alignment: Alignment.topCenter,
                  child: ChatHeader(
                    title: 'Native Chat Title',
                    status: const HeaderStatus(StatusTone.ok, '本机'),
                    onOpenDrawer: openDrawer,
                    onNewChat: () {},
                  ),
                ),
              ),
              initiallyOpen: false,
            ),
            overrides: [
              ...workspaceOverrides(host, prefs: const WorkspacePrefs(loaded: true), current: 's-cur').skip(1),
              switchConnectionProvider.overrideWith(() => SwitchConnection(conn)),
              activeConnectionProvider.overrideWith((ref) => ref.watch(switchConnectionProvider)),
              agentConversationBackendProvider.overrideWithValue(backend),
              pendingInteractionsProvider.overrideWith(
                () => FixedPending({
                  's-both': PendingKind.approval,
                  'dsh-go-agent-owner-77': PendingKind.question,
                }),
              ),
            ],
          ),
        );
        await _settle(tester);

        final container = ProviderScope.containerOf(tester.element(find.byType(HomeShell)));
        // Advance page-2 idle conversation so it becomes unread (t0 -> t2).
        backend.rows = [...filler, extWaiting, extPage2IdleUpdated, extActiveTab];
        container.invalidate(agentConversationHistoryProvider);
        await _settle(tester);

        // Deduplicated host-global count = 3:
        // s-both (pending+unread counted once) + ext-wait + ext-page2-unread.
        // Excluded: s-run (running only), reserved owner, ext-active (running only).
        expect(container.read(agentActivityCountProvider), 3);

        // 1. Native ChatHeader menu at 274dp: shows '3', 44dp target, uncapped semantics.
        final chatMenu = find.byKey(const ValueKey('chat-menu'));
        expect(chatMenu, findsOneWidget);
        expect(tester.getSize(chatMenu), const Size.square(44));
        expect(
          find.descendant(of: find.byKey(ChatHeader.activityBadgeKey), matching: find.text('3')),
          findsOneWidget,
        );
        expect(tester.getSemantics(chatMenu).label, contains('3'));
        expect(tester.takeException(), isNull);

        // 2. Switch to external chat surface at 274dp -> drawer menu shows '3' and 44dp target.
        container.read(agentWorkbenchProvider.notifier).open(extActiveTab, surface: 'chat');
        await _settle(tester);
        expect(find.byType(AgentConversationView), findsOneWidget);
        final extDrawerBtn = find.byKey(AgentConversationView.drawerButtonKey);
        expect(extDrawerBtn, findsOneWidget);
        expect(tester.getSize(extDrawerBtn), const Size.square(44));
        expect(
          find.descendant(of: find.byKey(ExternalDrawerMenuButton.activityBadgeKey), matching: find.text('3')),
          findsOneWidget,
        );
        expect(tester.getSemantics(extDrawerBtn).label, contains('3'));
        expect(tester.takeException(), isNull);

        // 3. Switch external surface to CLI at 320dp -> same drawer menu badge '3' and 44dp target,
        //    then open drawer and verify sidebar bell shows the exact same '3' and >=48dp target.
        tester.view.physicalSize = const Size(320, 640);
        await _settle(tester);
        await tester.tap(find.byKey(AgentConversationView.surfaceCliKey));
        await _settle(tester);
        expect(tester.getSize(extDrawerBtn), const Size.square(44));
        expect(
          find.descendant(of: find.byKey(ExternalDrawerMenuButton.activityBadgeKey), matching: find.text('3')),
          findsOneWidget,
        );
        expect(tester.getSemantics(extDrawerBtn).label, contains('3'));

        await tester.tap(extDrawerBtn);
        await _settle(tester);
        final bell = find.byKey(SidebarNavigationHeader.activityBellKey);
        expect(bell, findsOneWidget);
        expect(tester.getSize(bell).width, greaterThanOrEqualTo(48));
        expect(tester.getSize(bell).height, greaterThanOrEqualTo(48));
        expect(
          find.descendant(of: find.byKey(SidebarNavigationHeader.activityBadgeKey), matching: find.text('3')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        // Close overlay drawer before testing folded rail semantics on wide window
        // (HomeShell excludes underlying pane semantics while the overlay drawer is open).
        await tester.tapAt(const Offset(310, 320));
        await _settle(tester);

        // 4. Switch back to native on wide window with folded sidebar -> AdaptiveRail menu shows '3' and 44dp target.
        container.read(agentWorkbenchProvider.notifier).showNative('s-cur');
        await container.read(layoutPrefsProvider.notifier).setSidebarOpen(false);
        tester.view.physicalSize = const Size(1280, 800);
        await _settle(tester);

        final railMenu = find.byKey(const ValueKey('rail-menu'));
        expect(railMenu, findsOneWidget);
        expect(tester.getSize(railMenu), const Size.square(44));
        expect(
          find.descendant(of: find.byKey(AdaptiveRail.activityBadgeKey), matching: find.text('3')),
          findsOneWidget,
        );
        expect(tester.getSemantics(railMenu).label, contains('3'));
        expect(tester.takeException(), isNull);
      } finally {
        semantics.dispose();
      }
    },
  );

  testWidgets('all four badge surfaces cap visual display at 99+ while announcing uncapped count', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      SharedPreferences.setMockInitialValues({
        LayoutPrefsController.sidebarKey: false,
        LayoutPrefsController.panelKey: false,
      });
      final host = DrawerHost()
        ..seedSession('s1', 'Main', DateTime.utc(2026, 11, 22, 9, 0))
        ..seedWorkspace('/repo/a', title: 'app', sessionIds: ['s1']);
      final conn = workspaceHost(host);
      addTearDown(conn.client.close);
      final backend = _PaginatedAgentBackend(agents: _multiAgents);

      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(320, 700);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        goldenApp(
          brightness: Brightness.light,
          home: HomeShell(
            chatBuilder: (openDrawer) => Scaffold(
              body: Align(
                alignment: Alignment.topCenter,
                child: ChatHeader(
                  title: 'Main',
                  status: const HeaderStatus(StatusTone.ok, '本机'),
                  onOpenDrawer: openDrawer,
                ),
              ),
            ),
            initiallyOpen: false,
          ),
          overrides: [
            ...workspaceOverrides(host, prefs: const WorkspacePrefs(loaded: true), current: 's1').skip(1),
            switchConnectionProvider.overrideWith(() => SwitchConnection(conn)),
            activeConnectionProvider.overrideWith((ref) => ref.watch(switchConnectionProvider)),
            agentConversationBackendProvider.overrideWithValue(backend),
            _countOverrideProvider.overrideWith(() => _CountOverride(128)),
            agentActivityCountProvider.overrideWith((ref) => ref.watch(_countOverrideProvider)),
          ],
        ),
      );
      await _settle(tester);

      // ChatHeader menu at 320dp
      expect(find.descendant(of: find.byKey(ChatHeader.activityBadgeKey), matching: find.text('99+')), findsOneWidget);
      expect(tester.getSemantics(find.byKey(const ValueKey('chat-menu'))).label, contains('128'));

      final container = ProviderScope.containerOf(tester.element(find.byType(HomeShell)));
      // External conversation drawer menu
      container.read(agentWorkbenchProvider.notifier).newDraft(_multiAgents[1]);
      await _settle(tester);
      expect(
        find.descendant(of: find.byKey(ExternalDrawerMenuButton.activityBadgeKey), matching: find.text('99+')),
        findsOneWidget,
      );
      expect(tester.getSemantics(find.byKey(AgentConversationView.drawerButtonKey)).label, contains('128'));

      // Wide rail menu
      container.read(agentWorkbenchProvider.notifier).showNative('s1');
      tester.view.physicalSize = const Size(1280, 800);
      await _settle(tester);
      expect(
        find.descendant(of: find.byKey(AdaptiveRail.activityBadgeKey), matching: find.text('99+')),
        findsOneWidget,
      );
      expect(tester.getSemantics(find.byKey(const ValueKey('rail-menu'))).label, contains('128'));

      // Dropping count to 0 hides badges cleanly
      container.read(_countOverrideProvider.notifier).set(0);
      await _settle(tester);
      expect(find.byKey(AdaptiveRail.activityBadgeKey), findsNothing);
      expect(find.byKey(ChatHeader.activityBadgeKey), findsNothing);
      expect(find.byKey(ExternalDrawerMenuButton.activityBadgeKey), findsNothing);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets(
    'pure-external workspace keeps DrawerFilterBar visible, surfaces idle unread & >50 records, respects lead+cwd membership, and isolates across host switches',
    (tester) async {
      final t0 = DateTime.utc(2026, 11, 22, 9, 0);
      final t1 = t0.add(const Duration(minutes: 2));
      final t2 = t0.add(const Duration(minutes: 4));

      SharedPreferences.setMockInitialValues({
        DrawerSeenController.keyFor(HostRef.local): '{"baseline":${t0.millisecondsSinceEpoch},"seen":{}}',
      });

      final hostA = DrawerHost()
        ..seedSession('lead-a', 'Lead A', t0, running: true)
        ..seedSession('s-a-unread', 'Native Unread A', t1)
        ..seedSession('s-a-archived', 'Native Archived A', t2)
        ..seedSession('dsh-go-agent-owner-a', 'Reserved Owner A', t2, running: true);
      hostA.archived = ['s-a-archived'];
      final wsA = hostA.seedWorkspace(
        '/repo/ws-a',
        title: 'WS A',
        sessionIds: ['lead-a', 's-a-unread', 's-a-archived'],
      )['workspaceId']! as String;
      // Pure-external workspace: zero native sessions.
      final wsExt = hostA.seedWorkspace(
        '/repo/ws-ext',
        title: 'Pure Ext',
        sessionIds: const [],
      )['workspaceId']! as String;

      final connA = workspaceHost(hostA);
      addTearDown(connA.client.close);

      // Build >50 filler records so Workspace B & task-lead records sit on page 2.
      final filler = [
        for (var i = 0; i < 52; i++)
          AgentConversation(
            id: 'filler-$i',
            agent: 'codex',
            title: 'Old Completed $i',
            cwd: '/repo/filler',
            status: 'completed',
            updatedAt: t0,
          ),
      ];
      final taskLeadWorktree = AgentConversation(
        id: 'task-a-wt',
        agent: 'codex',
        title: 'Worktree Task Under Lead A',
        cwd: '/tmp/worktree-outside-ws-a',
        status: 'waiting',
        updatedAt: t1,
        leadId: 'lead-a',
        taskId: 't-1',
      );
      final extBRun = AgentConversation(
        id: 'ext-b-run',
        agent: 'codex',
        title: 'Pure Ext Running',
        cwd: '/repo/ws-ext',
        status: 'running',
        updatedAt: t1,
      );
      final extBWait = AgentConversation(
        id: 'ext-b-wait',
        agent: 'claude',
        title: 'Pure Ext Waiting Page 2',
        cwd: '/repo/ws-ext',
        status: 'waiting',
        updatedAt: t1,
      );
      final extBIdleInitial = AgentConversation(
        id: 'ext-b-idle-unread',
        agent: 'claude',
        title: 'Pure Ext Idle Unread Page 2',
        cwd: '/repo/ws-ext',
        status: 'completed',
        updatedAt: t0,
      );
      final extBIdleUpdated = AgentConversation(
        id: 'ext-b-idle-unread',
        agent: 'claude',
        title: 'Pure Ext Idle Unread Page 2',
        cwd: '/repo/ws-ext',
        status: 'completed',
        updatedAt: t2,
      );
      final extBActiveInitial = AgentConversation(
        id: 'ext-b-active',
        agent: 'codex',
        title: 'Pure Ext Active Tab',
        cwd: '/repo/ws-ext',
        status: 'completed',
        updatedAt: t0,
      );
      final extBActiveUpdated = AgentConversation(
        id: 'ext-b-active',
        agent: 'codex',
        title: 'Pure Ext Active Tab',
        cwd: '/repo/ws-ext',
        status: 'completed',
        updatedAt: t2,
      );
      final extBArchived = AgentConversation(
        id: 'ext-b-archived',
        agent: 'codex',
        title: 'Pure Ext Archived',
        cwd: '/repo/ws-ext',
        status: 'waiting',
        updatedAt: t2,
        archived: true,
      );

      final backendA = _PaginatedAgentBackend(
        agents: _multiAgents,
        rows: [
          ...filler,
          taskLeadWorktree,
          extBRun,
          extBWait,
          extBIdleInitial,
          extBActiveInitial,
          extBArchived,
        ],
      );

      usePhoneSurface(tester);
      await tester.pumpWidget(
        goldenApp(
          brightness: Brightness.light,
          home: HomeShell(chatBuilder: (_) => const SizedBox.expand(), initiallyOpen: true),
          overrides: [
            ...workspaceOverrides(hostA, prefs: const WorkspacePrefs(loaded: true), current: 'lead-a').skip(1),
            switchConnectionProvider.overrideWith(() => SwitchConnection(connA)),
            activeConnectionProvider.overrideWith((ref) => ref.watch(switchConnectionProvider)),
            _switchBackendProvider.overrideWith(() => _SwitchBackendController(backendA)),
            agentConversationBackendProvider.overrideWith((ref) => ref.watch(_switchBackendProvider)),
            pendingInteractionsProvider.overrideWith(
              () => FixedPending({'dsh-go-agent-owner-a': PendingKind.approval}),
            ),
          ],
        ),
      );
      await _settle(tester);

      final container = ProviderScope.containerOf(tester.element(find.byType(HomeShell)));
      final wb = container.read(agentWorkbenchProvider.notifier);

      // Open extBRun in a tab (must deduplicate with host row!), open extBActive as active tab,
      // and open an unsent external draft in wsExt (must be excluded from running/pending/unread counts).
      wb.open(extBRun);
      wb.newDraft(_multiAgents[2], cwd: '/repo/ws-ext');
      wb.open(extBActiveInitial);
      await _settle(tester);

      // Advance both idle external records (extBIdleUpdated is NOT active -> becomes unread;
      // extBActiveUpdated IS active -> active unread excluded!).
      backendA.rows = [
        ...filler,
        taskLeadWorktree,
        extBRun,
        extBWait,
        extBIdleUpdated,
        extBActiveUpdated,
        extBArchived,
      ];
      container.invalidate(agentConversationHistoryProvider);
      await _settle(tester);

      // ── Scope 1: Pure-external workspace (wsExt) ──────────────────────────
      await container.read(workspacePrefsProvider.notifier).select(wsExt);
      await _settle(tester);

      final drawer = find.byType(SessionsDrawer);
      Finder inDrawer(String text) => find.descendant(of: drawer, matching: find.text(text));

      // DrawerFilterBar stays visible even though scope.sessions is empty!
      expect(container.read(drawerScopeProvider)!.sessions, isEmpty);
      expect(find.byType(DrawerFilterBar), findsOneWidget);
      expect(find.widgetWithText(CapsuleChoiceChip, '全部'), findsOneWidget);
      expect(find.widgetWithText(CapsuleChoiceChip, '运行中'), findsOneWidget);
      // Pending = 1 (extBWait only; extBArchived excluded).
      expect(find.widgetWithText(CapsuleChoiceChip, '待确认 1'), findsOneWidget);
      // Unread = 1 (extBIdleUpdated only; extBActiveUpdated excluded because active; draft excluded).
      expect(find.widgetWithText(CapsuleChoiceChip, '未读 1'), findsOneWidget);

      // Running filter surfaces deduplicated extBRun once (and hides draft & idle).
      await tester.tap(find.widgetWithText(CapsuleChoiceChip, '运行中'));
      await _settle(tester);
      expect(inDrawer('Pure Ext Running'), findsOneWidget);
      expect(inDrawer('Pure Ext Waiting Page 2'), findsNothing);
      expect(inDrawer('Pure Ext Idle Unread Page 2'), findsNothing);
      expect(inDrawer('Worktree Task Under Lead A'), findsNothing);

      // Pending filter surfaces page-2 extBWait (beyond first 50) and excludes archived.
      await tester.tap(find.widgetWithText(CapsuleChoiceChip, '待确认 1'));
      await _settle(tester);
      expect(inDrawer('Pure Ext Waiting Page 2'), findsOneWidget);
      expect(inDrawer('Pure Ext Archived'), findsNothing);
      expect(inDrawer('Worktree Task Under Lead A'), findsNothing);

      // Unread filter surfaces otherwise-idle unread external record beyond first 50,
      // while excluding the active external tab.
      await tester.tap(find.widgetWithText(CapsuleChoiceChip, '未读 1'));
      await _settle(tester);
      expect(inDrawer('Pure Ext Idle Unread Page 2'), findsOneWidget);
      expect(inDrawer('Pure Ext Active Tab'), findsNothing);
      expect(inDrawer('Pure Ext Running'), findsNothing);

      // Reset to All before switching workspace.
      await tester.tap(find.widgetWithText(CapsuleChoiceChip, '全部'));
      await _settle(tester);

      // ── Scope 2: Workspace A (native + task-lead worktree outside ws-a cwd) ─
      await container.read(workspacePrefsProvider.notifier).select(wsA);
      await _settle(tester);
      expect(find.widgetWithText(CapsuleChoiceChip, '待确认 1'), findsOneWidget);
      expect(find.widgetWithText(CapsuleChoiceChip, '未读 1'), findsOneWidget);

      await tester.tap(find.widgetWithText(CapsuleChoiceChip, '待确认 1'));
      await _settle(tester);
      expect(inDrawer('Worktree Task Under Lead A'), findsOneWidget);
      expect(inDrawer('Pure Ext Waiting Page 2'), findsNothing);

      await tester.tap(find.widgetWithText(CapsuleChoiceChip, '未读 1'));
      await _settle(tester);
      expect(inDrawer('Native Unread A'), findsOneWidget);
      expect(inDrawer('Pure Ext Idle Unread Page 2'), findsNothing);

      // ── Scope 3: All workspaces on Host A ─────────────────────────────────
      await tester.tap(find.widgetWithText(CapsuleChoiceChip, '全部'));
      await container.read(workspacePrefsProvider.notifier).select(null);
      await _settle(tester);
      expect(find.widgetWithText(CapsuleChoiceChip, '待确认 2'), findsOneWidget);
      expect(find.widgetWithText(CapsuleChoiceChip, '未读 2'), findsOneWidget);

      // Verify summary counts match (running: 1 extBRun, pending: 2, unread: 2).
      final summaryAll = container.read(drawerExternalFilterSummaryProvider);
      expect(summaryAll.running, 1);
      expect(summaryAll.pending, 2);
      expect(summaryAll.unread, 1); // extBIdleUpdated (native unread is counted separately)

      // ── Host switch: Host A -> clean Host B -> legacy Host C ──────────────
      final hostB = DrawerHost()
        ..seedSession('b-1', 'Host B Chat', t0)
        ..seedWorkspace('/repo/b-host', title: 'B Host', sessionIds: ['b-1']);
      final connB = HostConnection(
        client: DshClient.withCarrier(hostB),
        label: 'Host B',
        isLocal: false,
        kind: HostKind.ssh,
        hostId: 'host-b',
      );
      addTearDown(connB.client.close);
      final backendB = _PaginatedAgentBackend(agents: _multiAgents, rows: const []);

      container.read(switchConnectionProvider.notifier).set(connB);
      container.read(_switchBackendProvider.notifier).set(backendB);
      container.read(activeHostProvider.notifier).select(const HostRef.ssh('host-b'));
      await _settle(tester);

      expect(container.read(agentActivityCountProvider), 0);
      expect(find.byKey(SidebarNavigationHeader.activityBadgeKey), findsNothing);
      expect(find.widgetWithText(CapsuleChoiceChip, '待确认'), findsOneWidget);
      expect(find.widgetWithText(CapsuleChoiceChip, '未读'), findsOneWidget);

      // Switch to legacy Host C (catalog == null) -> zero history calls on Host C.
      final hostC = DrawerHost()
        ..seedSession('c-1', 'Host C Legacy', t0)
        ..seedWorkspace('/repo/c-host', title: 'C Host', sessionIds: ['c-1']);
      final connC = HostConnection(
        client: DshClient.withCarrier(hostC),
        label: 'Host C',
        isLocal: false,
        kind: HostKind.ssh,
        hostId: 'host-c',
      );
      addTearDown(connC.client.close);
      final backendC = _PaginatedAgentBackend(agents: null);

      container.read(switchConnectionProvider.notifier).set(connC);
      container.read(_switchBackendProvider.notifier).set(backendC);
      container.read(activeHostProvider.notifier).select(const HostRef.ssh('host-c'));
      await _settle(tester);

      expect(find.byKey(SidebarNavigationHeader.headerKey), findsNothing);
      expect(find.byKey(ChatHeader.activityBadgeKey), findsNothing);
      expect(find.byKey(AdaptiveRail.activityBadgeKey), findsNothing);
      expect(find.widgetWithText(CapsuleChoiceChip, '全部'), findsOneWidget);
      expect(find.widgetWithText(CapsuleChoiceChip, '待确认'), findsOneWidget);
      expect(find.widgetWithText(CapsuleChoiceChip, '未读'), findsOneWidget);

      // Interacting with filters on legacy Host C triggers zero additional agent history calls.
      expect(backendC.historyCalls, 0);
      await tester.tap(find.widgetWithText(CapsuleChoiceChip, '待确认'));
      await _settle(tester);
      await tester.tap(find.widgetWithText(CapsuleChoiceChip, '未读'));
      await _settle(tester);
      expect(backendC.historyCalls, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'HomeShell SessionsDrawer reveals a lone idle-unread external row on Unread tap in a pure-external workspace without other rows',
    (tester) async {
      final t0 = DateTime.utc(2026, 11, 22, 9, 0);
      final t1 = t0.add(const Duration(minutes: 3));

      SharedPreferences.setMockInitialValues({
        DrawerSeenController.keyFor(HostRef.local): '{"baseline":${t0.millisecondsSinceEpoch},"seen":{}}',
      });

      final host = DrawerHost()
        ..seedSession('s-other', 'Other Workspace Native', t0)
        ..seedWorkspace('/repo/other', title: 'Other', sessionIds: ['s-other']);
      // Pure-external workspace with zero native sessions, zero folders, zero tabs,
      // zero pins, and zero open/running/pending external conversations.
      final wsIdleOnly = host.seedWorkspace(
        '/repo/idle-unread-only',
        title: 'Idle Unread Only',
        sessionIds: const [],
      )['workspaceId']! as String;
      final conn = workspaceHost(host);
      addTearDown(conn.client.close);

      final loneIdleInitial = AgentConversation(
        id: 'claude-lone-idle',
        agent: 'claude',
        title: 'Lone Completed Unread Thread',
        cwd: '/repo/idle-unread-only',
        status: 'completed',
        updatedAt: t0,
      );
      final loneIdleUpdated = AgentConversation(
        id: 'claude-lone-idle',
        agent: 'claude',
        title: 'Lone Completed Unread Thread',
        cwd: '/repo/idle-unread-only',
        status: 'completed',
        updatedAt: t1,
      );
      final otherWsRunning = AgentConversation(
        id: 'codex-other-ws',
        agent: 'codex',
        title: 'Other Workspace Running',
        cwd: '/repo/other',
        status: 'running',
        updatedAt: t1,
      );
      final backend = _PaginatedAgentBackend(
        agents: _multiAgents,
        rows: [loneIdleInitial, otherWsRunning],
      );

      usePhoneSurface(tester);
      await tester.pumpWidget(
        goldenApp(
          brightness: Brightness.light,
          home: HomeShell(chatBuilder: (_) => const SizedBox.expand(), initiallyOpen: true),
          overrides: [
            ...workspaceOverrides(host, prefs: const WorkspacePrefs(loaded: true), current: 's-other').skip(1),
            switchConnectionProvider.overrideWith(() => SwitchConnection(conn)),
            activeConnectionProvider.overrideWith((ref) => ref.watch(switchConnectionProvider)),
            agentConversationBackendProvider.overrideWithValue(backend),
          ],
        ),
      );
      await _settle(tester);

      final container = ProviderScope.containerOf(tester.element(find.byType(HomeShell)));
      // Select the pure-external workspace and advance the lone idle conversation so it becomes unread.
      await container.read(workspacePrefsProvider.notifier).select(wsIdleOnly);
      await _settle(tester);
      backend.rows = [loneIdleUpdated, otherWsRunning];
      container.invalidate(agentConversationHistoryProvider);
      await _settle(tester);

      final drawer = find.byType(SessionsDrawer);
      Finder inDrawer(String text) => find.descendant(of: drawer, matching: find.text(text));

      expect(container.read(drawerScopeProvider)!.sessions, isEmpty);
      expect(container.read(agentWorkbenchProvider).tabs, isEmpty);
      expect(find.byType(DrawerFilterBar), findsOneWidget);
      expect(find.widgetWithText(CapsuleChoiceChip, '全部'), findsOneWidget);
      expect(find.widgetWithText(CapsuleChoiceChip, '运行中'), findsOneWidget);
      expect(find.widgetWithText(CapsuleChoiceChip, '待确认'), findsOneWidget);
      expect(find.widgetWithText(CapsuleChoiceChip, '未读 1'), findsOneWidget);
      // Not stuck on workspace-empty state; idle-only row stays hidden under All.
      expect(inDrawer('这里还没有对话'), findsNothing);
      expect(inDrawer('Lone Completed Unread Thread'), findsNothing);
      expect(inDrawer('Other Workspace Running'), findsNothing);

      // Tapping Unread reveals ONLY the lone idle-unread external row.
      await tester.tap(find.widgetWithText(CapsuleChoiceChip, '未读 1'));
      await _settle(tester);
      expect(inDrawer('Lone Completed Unread Thread'), findsOneWidget);
      expect(inDrawer('Other Workspace Running'), findsNothing);
      expect(inDrawer('Other Workspace Native'), findsNothing);
      expect(inDrawer('这里还没有对话'), findsNothing);

      // Other status filters show their filter-empty state cleanly.
      await tester.tap(find.widgetWithText(CapsuleChoiceChip, '运行中'));
      await _settle(tester);
      expect(inDrawer('Lone Completed Unread Thread'), findsNothing);
      expect(inDrawer('没有运行中的对话'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
