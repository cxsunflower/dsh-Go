import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/adaptive_layout_state.dart';
import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/draft_store.dart';
import 'package:dsh_app/state/drawer_view_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/session_search.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/agents/agent_conversation_view.dart';
import 'package:dsh_app/ui/common/capsule_chip.dart';
import 'package:dsh_app/ui/common/status_dot.dart';
import 'package:dsh_app/ui/shell/drawer/agent_history_view.dart';
import 'package:dsh_app/ui/shell/drawer/agent_sidebar_widgets.dart';
import 'package:dsh_app/ui/shell/drawer/mixed_conversation_list.dart';
import 'package:dsh_app/ui/shell/home_shell.dart';
import 'package:dsh_app/ui/shell/session_search_page.dart';
import 'package:dsh_app/ui/shell/sessions_drawer.dart';
import 'package:dsh_app/ui/theme/glass.dart';
import 'package:dsh_app/ui/workspace/workspace_switcher.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../search/support.dart' show FakeContentSearch;
import '../shell/golden_harness.dart';
import '../workspace/support.dart';
import 'support.dart';

class _SidebarAgentBackend implements AgentConversationBackend {
  _SidebarAgentBackend({this.agents, List<AgentConversation> historyRows = const [], this.onCreate, this.historyPage})
    : historyRows = List<AgentConversation>.of(historyRows);

  final List<AgentConversationAgent>? agents;
  List<AgentConversation> historyRows;
  final Future<AgentConversation> Function(String agent, String? prompt)? onCreate;
  final AgentConversationPage Function(AgentHistoryQuery query)? historyPage;

  @override
  Future<List<AgentConversationAgent>?> catalog() async => agents;

  @override
  Future<AgentConversationPage> history(AgentHistoryQuery query) async =>
      historyPage?.call(query) ??
      AgentConversationPage(
        conversations: [
          for (final row in historyRows)
            if ((query.cwd == null || row.cwd == query.cwd) &&
                (query.agent == null || row.agent == query.agent) &&
                row.title.contains(query.query ?? ''))
              row,
        ],
      );

  @override
  Future<AgentConversation> create({
    required String requestId,
    required String agent,
    String? cwd,
    String? workspaceId,
    String? model,
    String surface = 'chat',
    String? prompt,
  }) => onCreate != null ? onCreate!(agent, prompt) : throw UnimplementedError();

  final List<String> deleteRequests = [];

  @override
  Future<AgentConversation> resume(
    String id, {
    required String requestId,
    String surface = 'chat',
    bool restart = false,
  }) => throw UnimplementedError();

  @override
  Future<bool> supportsManagement() async => false;

  @override
  Future<AgentConversation> update(
    String id, {
    required String requestId,
    String? title,
    bool? pinned,
    bool? archived,
  }) => throw UnimplementedError();

  @override
  Future<String> renameNativeSession(String sessionId, String title) => throw UnimplementedError();

  @override
  Future<void> delete(String id, {required String requestId}) async {
    deleteRequests.add(id);
    historyRows.removeWhere((row) => row.id == id);
  }

  @override
  Future<List<CollaborationItem>> transcript(String id) async => const [];
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump(const Duration(milliseconds: 350));
}

Future<(DrawerHost, ProviderContainer)> _pumpSidebar(
  WidgetTester tester, {
  required _SidebarAgentBackend backend,
  DrawerHost? drawerHost,
  SessionContentSearch? contentSearch,
  Brightness brightness = Brightness.light,
  Size surfaceSize = const Size(390, 844),
  double textScale = 1.0,
  bool initiallyOpen = true,
  ReadListIdentity? preferenceOwner,
  Map<String, Object> prefs = const {},
}) async {
  SharedPreferences.setMockInitialValues(prefs);
  final host = drawerHost ?? DrawerHost();
  final midnight = DateTime(DateTime.now().year, DateTime.now().month, DateTime.now().day);
  host.seedSession('lead-1', 'Lead Orchestrator', midnight.add(const Duration(seconds: 4)), running: true);
  host.seedSession('s-normal', 'Normal DSH Chat', midnight.add(const Duration(seconds: 2)));
  // Reserved terminal-only DSH owner (cold, blank=false) must NEVER appear in drawer or search.
  host.seedSession('dsh-go-agent-owner-0001', 'Owner Ghost', midnight.add(const Duration(seconds: 3)));
  host.pinned = ['lead-1'];

  tester.view.devicePixelRatio = 2;
  tester.view.physicalSize = Size(surfaceSize.width * 2, surfaceSize.height * 2);
  tester.view.padding = const FakeViewPadding(top: 24 * 2, bottom: 16 * 2);
  tester.view.viewPadding = const FakeViewPadding(top: 24 * 2, bottom: 16 * 2);
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    goldenApp(
      brightness: brightness,
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
          child: HomeShell(chatBuilder: (_) => const SizedBox.expand(), initiallyOpen: initiallyOpen),
        ),
      ),
      overrides: [
        ...workspaceOverrides(host, prefs: const WorkspacePrefs(loaded: true), current: 's-normal'),
        agentConversationBackendProvider.overrideWithValue(backend),
        if (preferenceOwner != null) verifiedHostPreferenceIdentityProvider.overrideWithValue(preferenceOwner),
        if (contentSearch != null) sessionContentSearchProvider.overrideWithValue(contentSearch),
      ],
    ),
  );
  await _settle(tester);
  final container = ProviderScope.containerOf(tester.element(find.byType(HomeShell)));
  final client = container.read(activeConnectionProvider).value!.client;
  addTearDown(client.close);
  return (host, container);
}

void main() {
  test('native search filters reserved dsh-go-agent-owner- sessionId while keeping Lead and normal sessions', () {
    final now = DateTime.utc(2026, 11, 21, 7, 0);
    final results = deriveSessionSearchResults(
      query: 'chat',
      sessions: [
        SessionSummary(
          sessionId: 'dsh-go-agent-owner-deadbeef',
          updatedAt: now,
          running: false,
          blank: false,
          agentAvailable: false,
          cwd: '/repo/app',
          projections: const SessionProjections(1, {'title': 'Reserved owner chat'}),
        ),
        SessionSummary(
          sessionId: 'lead-1',
          updatedAt: now,
          running: true,
          blank: false,
          agentAvailable: true,
          cwd: '/repo/app',
          projections: const SessionProjections(1, {'title': 'Lead chat'}),
        ),
      ],
    );
    expect(results.active.map((r) => r.session.sessionId), ['lead-1']);
  });

  testWidgets('legacy host hides agent mode bar and preserves native drawer', (tester) async {
    final backend = _SidebarAgentBackend(agents: null);
    final search = FakeContentSearch(
      results: {
        'legacy': (items: [(sessionId: 's-normal', snippet: 'legacy message body')], hasMore: false),
      },
    );
    await _pumpSidebar(tester, backend: backend, contentSearch: search);

    expect(find.byKey(AgentSidebarModeBar.barKey), findsNothing);
    expect(find.widgetWithText(SessionSearchBar, '搜索对话').hitTestable(), findsOneWidget);
    expect(find.widgetWithText(SessionTile, 'Lead Orchestrator'), findsOneWidget);
    expect(find.widgetWithText(SessionTile, 'Normal DSH Chat'), findsOneWidget);
    // Reserved terminal-only owner sessionId is filtered even on legacy/warm lists.
    expect(find.text('Owner Ghost'), findsNothing);

    await tester.tap(find.widgetWithText(SessionSearchBar, '搜索对话'));
    await _settle(tester);
    final page = find.byType(SessionSearchPage);
    expect(find.descendant(of: page, matching: find.text('历史')), findsNothing);
    expect(find.descendant(of: page, matching: find.text('DSH')), findsNothing);
    await tester.enterText(find.descendant(of: page, matching: find.byType(TextField)), 'legacy');
    await _settle(tester);
    expect(find.widgetWithText(SearchResultTile, 'Normal DSH Chat'), findsOneWidget);
    expect(find.widgetWithText(SearchResultTile, 'legacy message body'), findsOneWidget);
  });

  testWidgets('open and history share the original search directly below the drawer header', (tester) async {
    await _pumpSidebar(
      tester,
      backend: _SidebarAgentBackend(agents: const [AgentConversationAgent(id: 'dsh')]),
    );
    final drawer = find.byType(SessionsDrawer);
    final search = find.widgetWithText(SessionSearchBar, '搜索对话');
    final workspace = find.byType(WorkspaceSwitcher);
    final tabs = find.byKey(AgentSidebarModeBar.barKey);

    Offset searchPosition() {
      expect(find.descendant(of: drawer, matching: find.byType(SessionSearchBar)), findsOneWidget);
      expect(find.descendant(of: drawer, matching: find.byType(TextField)), findsNothing);
      expect(search.hitTestable(), findsOneWidget);
      final header = find.descendant(of: drawer, matching: find.byKey(const ValueKey('brand')));
      expect(tester.getTopLeft(search).dy, tester.getBottomLeft(header).dy);
      final pill = tester.getRect(find.descendant(of: search, matching: find.byType(GlassSurface)));
      final workspaceRect = tester.getRect(workspace);
      expect(workspaceRect.height, greaterThan(0));
      expect(pill.bottom, lessThanOrEqualTo(workspaceRect.top));
      expect(workspaceRect.bottom, lessThanOrEqualTo(tester.getTopLeft(tabs).dy));
      return pill.topLeft;
    }

    final openPosition = searchPosition();
    await tester.tap(search);
    await _settle(tester);
    final page = find.byType(SessionSearchPage);
    expect(find.descendant(of: page, matching: find.text('DSH')), findsOneWidget);
    expect(find.descendant(of: page, matching: find.text('历史')), findsOneWidget);
    await tester.enterText(find.descendant(of: page, matching: find.byType(TextField)), 'Lead');
    await _settle(tester);
    expect(find.widgetWithText(SearchResultTile, 'Lead Orchestrator'), findsOneWidget);
    await tester.tap(find.byTooltip('返回'));
    await _settle(tester);
    expect(find.widgetWithText(SessionTile, 'Lead Orchestrator').hitTestable(), findsOneWidget);

    await tester.tap(find.text('历史'));
    await _settle(tester);
    expect(searchPosition(), openPosition);
    expect(find.descendant(of: drawer, matching: find.textContaining('筛选历史对话')), findsNothing);
    expect(find.descendant(of: drawer, matching: find.byTooltip('更多操作')), findsNothing);
  });

  testWidgets('search from the history drawer starts on DSH and shares its query with agent history', (tester) async {
    const snippet = 'Parser output was truncated';
    final contentSearch = FakeContentSearch(
      results: {
        'Parser': (items: [(sessionId: 's-normal', snippet: snippet)], hasMore: false),
      },
    );
    final backend = _SidebarAgentBackend(
      agents: const [
        AgentConversationAgent(id: 'codex'),
        AgentConversationAgent(id: 'claude'),
      ],
      historyRows: [
        for (final (agent, title) in [
          ('codex', 'Parser cleanup'),
          ('codex', 'Review notes'),
          ('claude', 'Parser logs'),
        ])
          AgentConversation(
            id: title,
            agent: agent,
            title: title,
            cwd: '/repo/app',
            status: 'completed',
            updatedAt: DateTime.utc(2026, 11, 21),
          ),
      ],
    );
    final (_, container) = await _pumpSidebar(tester, backend: backend, contentSearch: contentSearch);
    await tester.tap(find.text('历史'));
    await _settle(tester);

    await tester.tap(find.widgetWithText(SessionSearchBar, '搜索对话'));
    await _settle(tester);
    final page = find.byType(SessionSearchPage);
    Finder onPage(Finder finder) => find.descendant(of: page, matching: finder);
    final field = onPage(find.byType(TextField));
    final nativeScope = onPage(find.text('DSH'));
    final historyScope = onPage(find.text('历史'));
    expect(field, findsOneWidget);
    expect(tester.getBottomLeft(field).dy, lessThanOrEqualTo(tester.getTopLeft(nativeScope).dy));
    expect(tester.getBottomLeft(field).dy, lessThanOrEqualTo(tester.getTopLeft(historyScope).dy));

    await tester.enterText(field, 'Parser');
    await _settle(tester);
    expect(contentSearch.calls, ['Parser']);
    expect(find.byType(SearchResultTile), findsOneWidget);
    expect(find.widgetWithText(SearchResultTile, 'Normal DSH Chat'), findsOneWidget);
    expect(find.widgetWithText(SearchResultTile, snippet), findsOneWidget);

    await tester.tap(historyScope);
    await _settle(tester);
    expect(tester.widget<TextField>(field).controller!.text, 'Parser');
    final match = onPage(find.byKey(AgentHistoryView.rowKey('Parser cleanup')));
    final crossAgent = onPage(find.byKey(AgentHistoryView.rowKey('Parser logs')));
    final other = onPage(find.byKey(AgentHistoryView.rowKey('Review notes')));
    expect(match, findsOneWidget);
    expect(crossAgent, findsOneWidget);
    expect(other, findsNothing);
    expect(onPage(find.byType(SearchResultTile)), findsNothing);

    final codex = onPage(find.byKey(AgentHistoryView.agentFilterKey('codex')));
    await tester.tap(codex);
    await _settle(tester);
    expect(tester.widget<CapsuleChoiceChip>(codex).selected, isTrue);
    expect(match, findsOneWidget);
    expect(other, findsNothing);
    expect(crossAgent, findsNothing);

    await tester.tap(onPage(find.byTooltip('清除')));
    await _settle(tester);
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    expect(match, findsOneWidget);
    expect(other, findsOneWidget);
    expect(crossAgent, findsNothing);

    await tester.enterText(field, 'Review');
    await _settle(tester);
    expect(other, findsOneWidget);
    expect(match, findsNothing);
    await tester.tap(onPage(find.byTooltip('返回')));
    await _settle(tester);
    expect(page, findsNothing);
    expect(find.byType(AgentHistoryView), findsOneWidget);
    expect(find.widgetWithText(SessionSearchBar, '搜索对话').hitTestable(), findsOneWidget);
    expect(tester.testTextInput.isVisible, isFalse);

    await tester.tap(find.widgetWithText(SessionSearchBar, '搜索对话'));
    await _settle(tester);
    await tester.tap(historyScope);
    await _settle(tester);
    await tester.tap(other);
    await _settle(tester);
    expect(page, findsNothing);
    expect(find.byType(SessionSearchBar).hitTestable(), findsNothing);
    expect(container.read(agentWorkbenchProvider).activeTab?.conversation?.id, 'Review notes');
  });

  testWidgets('returning to DSH searches the keyword last edited in history', (tester) async {
    final contentSearch = FakeContentSearch();
    await _pumpSidebar(
      tester,
      backend: _SidebarAgentBackend(agents: const [AgentConversationAgent(id: 'codex')]),
      contentSearch: contentSearch,
    );
    await tester.tap(find.widgetWithText(SessionSearchBar, '搜索对话'));
    await _settle(tester);
    final page = find.byType(SessionSearchPage);
    final field = find.descendant(of: page, matching: find.byType(TextField));
    await tester.enterText(field, 'Lead');
    await _settle(tester);
    expect(find.widgetWithText(SearchResultTile, 'Lead Orchestrator'), findsOneWidget);

    await tester.tap(find.descendant(of: page, matching: find.text('历史')));
    await _settle(tester);
    expect(tester.widget<TextField>(field).controller!.text, 'Lead');
    await tester.enterText(field, 'Normal');
    await _settle(tester);
    await tester.tap(find.descendant(of: page, matching: find.text('DSH')));
    await _settle(tester);
    expect(tester.widget<TextField>(field).controller!.text, 'Normal');
    expect(contentSearch.calls.last, 'Normal');
    expect(find.widgetWithText(SearchResultTile, 'Normal DSH Chat'), findsOneWidget);
    expect(find.widgetWithText(SearchResultTile, 'Lead Orchestrator'), findsNothing);
  });

  testWidgets('mixed sidebar shows DSH once, nests child tasks under Lead, merges filters & multi-select safely', (
    tester,
  ) async {
    final now = DateTime.utc(2026, 11, 21, 7, 0);
    final backend = _SidebarAgentBackend(
      agents: const [
        AgentConversationAgent(id: 'dsh', chat: true, cli: false),
        AgentConversationAgent(id: 'claude', models: ['sonnet'], chat: true, cli: true),
        AgentConversationAgent(id: 'codex', models: ['gpt-5'], chat: true, cli: true),
      ],
      historyRows: [
        // Duplicates native Lead row -> must NOT render twice!
        AgentConversation(
          id: 'dsh-row-lead-1',
          agent: 'dsh',
          title: 'Lead Orchestrator',
          cwd: '/repo/app',
          status: 'running',
          updatedAt: now,
          nativeId: 'lead-1',
        ),
        // Child task under Lead -> nests directly under lead-1!
        AgentConversation(
          id: 'child-claude-1',
          agent: 'claude',
          title: 'Audit drawer diff',
          cwd: '/repo/app',
          status: 'running',
          updatedAt: now,
          leadId: 'lead-1',
          taskId: 'task-1',
        ),
        // Standalone running external conversation -> appears in mixed open list!
        AgentConversation(
          id: 'standalone-codex-1',
          agent: 'codex',
          title: 'Refactor parser',
          cwd: '/repo/app',
          status: 'running',
          updatedAt: now,
        ),
      ],
    );

    final (_, container) = await _pumpSidebar(tester, backend: backend);

    expect(find.byKey(AgentSidebarModeBar.barKey), findsOneWidget);
    // DSH Lead shown exactly once (no duplicate from history).
    expect(find.text('Lead Orchestrator'), findsOneWidget);
    // Reserved owner filtered out.
    expect(find.text('Owner Ghost'), findsNothing);
    // Child task nested under Lead.
    final leadRect = tester.getRect(find.widgetWithText(SessionTile, 'Lead Orchestrator'));
    final childFinder = find.byKey(MixedConversationList.childTaskTileKey('lead-1', 'conv:child-claude-1'));
    expect(childFinder, findsOneWidget);
    expect(tester.getRect(childFinder).top, greaterThan(leadRect.top));
    // Standalone Codex open row visible.
    final codexFinder = find.byKey(MixedConversationList.externalTileKey('conv:standalone-codex-1'));
    expect(codexFinder, findsOneWidget);

    // Filter by Running -> keeps running external rows + running Lead, hides idle Normal DSH Chat.
    await tester.tap(find.widgetWithText(CapsuleChoiceChip, '运行中'));
    await _settle(tester);
    expect(codexFinder, findsOneWidget);
    expect(childFinder, findsOneWidget);
    expect(find.widgetWithText(SessionTile, 'Normal DSH Chat'), findsNothing);

    // Back to All.
    await tester.tap(find.widgetWithText(CapsuleChoiceChip, '全部'));
    await _settle(tester);

    // Starting multi-select keeps the explicitly chosen native row and leaves other rows visible.
    container.read(drawerSelectionProvider.notifier).start('s-normal');
    await _settle(tester);
    expect(container.read(drawerSelectionProvider), {'s-normal'});
    expect(codexFinder, findsOneWidget);
    container.read(drawerSelectionProvider.notifier).end();
    await _settle(tester);

    // Switch to History mode.
    await tester.tap(find.text('历史'));
    await _settle(tester);
    expect(find.byType(AgentHistoryView), findsOneWidget);

    // Switch back to Open mode and tap standalone external row -> opens it in workbench.
    await tester.tap(find.text('进行中'));
    await _settle(tester);
    await tester.tap(codexFinder);
    await _settle(tester);
    expect(container.read(agentWorkbenchProvider).activeTab?.conversation?.id, 'standalone-codex-1');
  });

  testWidgets('pin and folder membership surface idle external chats and survive native inventory refresh', (
    tester,
  ) async {
    const owner = ReadListIdentity('account-a');
    final requestedCursors = <String?>[];
    final now = DateTime.utc(2026);
    final pinned = AgentConversation(
      id: 'codex:one',
      agent: 'codex',
      title: 'Release plan',
      pinned: true,
      cwd: '/repo',
      status: 'idle',
      updatedAt: now,
    );
    final filed = AgentConversation(
      id: 'claude:two',
      agent: 'claude',
      title: 'Design options',
      cwd: '/repo',
      status: 'idle',
      updatedAt: now,
    );
    final (_, container) = await _pumpSidebar(
      tester,
      preferenceOwner: owner,
      surfaceSize: const Size(420, 1100),
      backend: _SidebarAgentBackend(
        agents: const [
          AgentConversationAgent(id: 'claude'),
          AgentConversationAgent(id: 'codex'),
        ],
        historyPage: (query) {
          requestedCursors.add(query.cursor);
          return switch (query.cursor) {
            null => AgentConversationPage(conversations: [pinned], nextCursor: 'older'),
            'older' => AgentConversationPage(conversations: [filed], nextCursor: 'unused'),
            _ => const AgentConversationPage(conversations: []),
          };
        },
      ),
    );
    final key = drawerAgentMemberKey(owner, filed.id);
    final folderController = container.read(drawerViewProvider.notifier);
    final folderId = (await folderController.createFolder('Review', sessionIds: [key, 'lead-1']))!;
    await folderController.forgetMissing({'lead-1', 's-normal'});
    await _settle(tester);
    expect(container.read(drawerViewProvider).folderOf[key], folderId);
    expect(requestedCursors, contains('older'));
    final pinRow = find.byKey(MixedConversationList.externalTileKey('conv:${pinned.id}'));
    final fileRow = find.byKey(MixedConversationList.externalTileKey('conv:${filed.id}'));
    expect(tester.getTopLeft(find.byKey(const ValueKey('pinned-label'))).dy, lessThan(tester.getTopLeft(pinRow).dy));
    expect(find.descendant(of: find.byKey(ValueKey('folder-body-$folderId')), matching: fileRow), findsOneWidget);
    final pinnedLead = find.widgetWithText(SessionTile, 'Lead Orchestrator');
    expect(tester.getTopLeft(pinnedLead).dy, lessThan(tester.getTopLeft(fileRow).dy));
    container.read(drawerSelectionProvider.notifier).start('s-normal');
    await _settle(tester);
    await tester.tap(fileRow);
    expect(container.read(drawerSelectionProvider), {'s-normal', key});
    expect(container.read(agentWorkbenchProvider).activeTab?.conversation?.id, isNull);
    container.read(drawerSelectionProvider.notifier).end();
    await folderController.toggleCollapsed(folderId);
    await _settle(tester);
    expect(fileRow.hitTestable(), findsNothing);
    expect(pinRow.hitTestable(), findsOneWidget);
  });

  for (final filter in [DrawerFilter.running, DrawerFilter.pending, DrawerFilter.unread]) {
    testWidgets('a matching child remains visible once and opens when its parent misses ${filter.name}', (
      tester,
    ) async {
      AgentConversation child(int minute) => AgentConversation(
        id: 'child',
        agent: 'codex',
        title: 'Child task',
        cwd: '/repo/app',
        status: filter == DrawerFilter.pending ? 'waiting' : 'running',
        updatedAt: DateTime.utc(2026, 11, 21, 7, minute),
        leadId: 's-normal',
        taskId: 'task-1',
      );
      final backend = _SidebarAgentBackend(
        agents: const [AgentConversationAgent(id: 'codex')],
        historyRows: [child(0)],
      );
      final (_, container) = await _pumpSidebar(tester, backend: backend);
      expect(find.byKey(MixedConversationList.childTaskTileKey('s-normal', 'conv:child')), findsOneWidget);
      if (filter == DrawerFilter.unread) {
        backend.historyRows = [child(1)];
        container.invalidate(agentConversationHistoryProvider);
        await _settle(tester);
      }
      final expectedLabel = filter == DrawerFilter.running ? filter.label : '${filter.label} 1';
      final chip = find.widgetWithText(CapsuleChoiceChip, expectedLabel);
      await tester.ensureVisible(chip);
      await tester.tap(chip);
      await _settle(tester);
      expect(find.widgetWithText(SessionTile, 'Normal DSH Chat'), findsNothing);
      final task = find.text('Child task');
      expect(task, findsOneWidget);
      await tester.tap(task);
      await _settle(tester);
      expect(container.read(agentWorkbenchProvider).activeTab?.conversation?.id, 'child');
    });
  }

  testWidgets('workspace A, B and all scope local rows while the workbench tabs stay available', (tester) async {
    final host = DrawerHost();
    final a = host.seedWorkspace('/repo/A')['workspaceId']! as String;
    final b = host.seedWorkspace('/repo/B')['workspaceId']! as String;
    const agent = AgentConversationAgent(id: 'codex');
    final (_, container) = await _pumpSidebar(
      tester,
      drawerHost: host,
      backend: _SidebarAgentBackend(
        agents: const [agent],
        historyRows: [
          AgentConversation(
            id: 'run-a',
            agent: agent.id,
            title: 'Running in A',
            cwd: '/repo/A',
            status: 'running',
            updatedAt: DateTime.utc(2026, 11, 21),
          ),
        ],
      ),
      surfaceSize: const Size(1280, 800),
      initiallyOpen: false,
      prefs: const {LayoutPrefsController.sidebarKey: true, LayoutPrefsController.panelKey: false},
    );
    final workbench = container.read(agentWorkbenchProvider.notifier);
    final workspaces = container.read(workspacePrefsProvider.notifier);
    await workspaces.select(a);
    await _settle(tester);
    final tabA = workbench.newDraft(agent);
    final sidebar = find.byKey(const ValueKey('persistent-sidebar'));
    final run = find.descendant(of: sidebar, matching: find.text('Running in A'));
    await tester.tap(run);
    await _settle(tester);
    expect(container.read(agentWorkbenchProvider).activeTab?.conversation?.id, 'run-a');
    Finder row(String tab) =>
        find.descendant(of: sidebar, matching: find.byKey(MixedConversationList.externalTileKey('tab:$tab')));
    final rowA = row(tabA);
    expect(rowA, findsOneWidget);
    expect(run, findsOneWidget);

    await workspaces.select(b);
    await _settle(tester);
    expect(run, findsNothing);
    expect(rowA, findsNothing);
    expect(find.descendant(of: sidebar, matching: find.text('这里还没有对话')), findsOneWidget);

    await workspaces.select(a);
    await _settle(tester);
    final tabB = workbench.newDraft(agent, cwd: '/repo/B/');
    final rowB = row(tabB);
    await _settle(tester);
    expect(rowA, findsOneWidget);
    expect(rowB, findsNothing);
    await workspaces.select(b);
    await _settle(tester);
    expect(rowB, findsOneWidget);
    expect(rowA, findsNothing);
    workbench.activate(tabA);
    await _settle(tester);
    expect(container.read(agentWorkbenchProvider).activeKey, tabA);
    expect(rowA, findsNothing);
    expect(rowB, findsOneWidget);

    await workspaces.select(null);
    await _settle(tester);
    expect(rowA, findsOneWidget);
    expect(rowB, findsOneWidget);
    expect(run, findsOneWidget);
    await tester.tap(rowB);
    await _settle(tester);
    expect(container.read(agentWorkbenchProvider).activeKey, tabB);
    await tester.tap(rowA);
    await _settle(tester);
    expect(container.read(agentWorkbenchProvider).activeKey, tabA);
  });

  testWidgets('permanent wide sidebar renders mixed conversations cleanly in dark mode at 1.3x scale', (tester) async {
    final now = DateTime.utc(2026, 11, 21, 7, 0);
    final backend = _SidebarAgentBackend(
      agents: const [
        AgentConversationAgent(id: 'dsh', chat: true, cli: false),
        AgentConversationAgent(id: 'claude', models: ['sonnet'], chat: true, cli: true),
      ],
      historyRows: [
        AgentConversation(
          id: 'ext-wide-1',
          agent: 'claude',
          title: 'Wide sidebar external thread',
          cwd: '/repo/app',
          status: 'running',
          updatedAt: now,
        ),
      ],
    );

    await _pumpSidebar(
      tester,
      backend: backend,
      brightness: Brightness.dark,
      surfaceSize: const Size(1280, 800),
      textScale: 1.3,
      initiallyOpen: false,
      prefs: const {LayoutPrefsController.sidebarKey: true, LayoutPrefsController.panelKey: false},
    );

    expect(find.byKey(const ValueKey('persistent-sidebar')), findsOneWidget);
    expect(find.text('Wide sidebar external thread'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'same-provider 2-conversation titles stay consistent across sidebar and history without saving prompts or resurrecting stopped rights',
    (tester) async {
      final now = DateTime.utc(2026, 11, 21, 9, 0);
      var seq = 0;
      const codexAgent = AgentConversationAgent(id: 'codex', models: ['gpt-5'], chat: true, cli: true);
      final stoppedRow2 = AgentConversation(
        id: 'codex-2',
        agent: 'codex',
        title: 'Fix auth timeout',
        cwd: '/repo/app',
        status: 'stopped',
        updatedAt: now.add(const Duration(minutes: 2)),
        ownerSessionId: 'owner-codex-2',
        terminalId: null,
        canResume: false,
      );
      final backend = _SidebarAgentBackend(
        agents: const [
          AgentConversationAgent(id: 'dsh', chat: true, cli: false),
          codexAgent,
        ],
        historyRows: [
          AgentConversation(
            id: 'codex-1',
            agent: 'codex',
            title: 'codex',
            cwd: '/repo/app',
            status: 'running',
            updatedAt: now.add(const Duration(minutes: 1)),
            ownerSessionId: 'owner-codex-1',
            terminalId: 'pty-codex-1',
            canResume: true,
          ),
          stoppedRow2,
        ],
        onCreate: (agent, prompt) async {
          seq++;
          return AgentConversation(
            id: 'codex-$seq',
            agent: agent,
            // Bridge create returns provider placeholder before native history catches up.
            title: agent,
            cwd: '/repo/app',
            status: 'running',
            updatedAt: now,
            ownerSessionId: 'owner-codex-$seq',
            terminalId: 'pty-codex-$seq',
            canResume: true,
          );
        },
      );

      final (_, container) = await _pumpSidebar(
        tester,
        backend: backend,
        surfaceSize: const Size(1280, 800),
        initiallyOpen: false,
        prefs: const {LayoutPrefsController.sidebarKey: true, LayoutPrefsController.panelKey: false},
      );

      final wb = container.read(agentWorkbenchProvider.notifier);
      final tab1 = wb.newDraft(codexAgent, cwd: '/repo/app');
      await wb.start(tab1, prompt: 'Refactor parser\nsecond line');
      final tab2 = wb.newDraft(codexAgent, surface: 'cli', cwd: '/repo/app');
      await wb.start(tab2);
      await _settle(tester);

      // Both same-provider Codex conversations show distinct titles in the sidebar;
      // neither falls back to raw 'codex' placeholder, and stopped row 2 keeps stopped status.
      final sidebar = find.byKey(const ValueKey('persistent-sidebar'));
      expect(find.byKey(const ValueKey('agent-conversation-tab-bar')), findsNothing);
      expect(find.descendant(of: sidebar, matching: find.text('Refactor parser')), findsOneWidget);
      expect(find.descendant(of: sidebar, matching: find.text('Fix auth timeout')), findsOneWidget);
      expect(find.descendant(of: sidebar, matching: find.text('codex')), findsNothing);

      // Filtering by Running keeps running codex-1 and hides stopped codex-2 (host stopped row is authoritative).
      await tester.tap(find.widgetWithText(CapsuleChoiceChip, '运行中'));
      await _settle(tester);
      expect(find.descendant(of: sidebar, matching: find.text('Refactor parser')), findsOneWidget);
      expect(find.descendant(of: sidebar, matching: find.text('Fix auth timeout')), findsNothing);
      await tester.tap(find.widgetWithText(CapsuleChoiceChip, '全部'));
      await _settle(tester);

      // Switch to History view -> consistent titles for both conversations, and tapping stopped codex-2
      // opens the exact stopped row without resurrecting stale terminalId or canResume.
      await tester.tap(find.text('历史'));
      await _settle(tester);
      expect(find.byType(AgentHistoryView), findsOneWidget);
      expect(
        find.descendant(of: find.byType(AgentHistoryView), matching: find.text('Refactor parser')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: find.byType(AgentHistoryView), matching: find.text('Fix auth timeout')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(AgentHistoryView.rowKey('codex-2')));
      await _settle(tester);
      final opened2 = container.read(agentWorkbenchProvider).activeTab!.conversation!;
      expect(opened2.id, 'codex-2');
      expect(opened2.status, 'stopped');
      expect(opened2.terminalId, isNull);
      expect(opened2.canResume, isFalse);

      // When host history later provides a real title for codex-1, history and sidebar both upgrade.
      backend.historyRows = [
        AgentConversation(
          id: 'codex-1',
          agent: 'codex',
          title: 'Parser cleanup summary',
          cwd: '/repo/app',
          status: 'running',
          updatedAt: now.add(const Duration(minutes: 3)),
          ownerSessionId: 'owner-codex-1',
          terminalId: 'pty-codex-1',
          canResume: true,
        ),
        stoppedRow2,
      ];
      container.invalidate(agentConversationHistoryProvider);
      await _settle(tester);
      expect(
        find.descendant(of: find.byType(AgentHistoryView), matching: find.text('Parser cleanup summary')),
        findsOneWidget,
      );

      await tester.tap(find.text('进行中'));
      await _settle(tester);
      expect(find.descendant(of: sidebar, matching: find.text('Parser cleanup summary')), findsOneWidget);

      // SharedPreferences must never contain saved prompts or conversation titles.
      final prefs = await SharedPreferences.getInstance();
      for (final key in prefs.getKeys().where((k) => k.startsWith('agentWorkbench.'))) {
        final raw = prefs.getString(key) ?? '';
        expect(raw, isNot(contains('Refactor parser')));
        expect(raw, isNot(contains('Parser cleanup summary')));
        expect(raw, isNot(contains('Fix auth timeout')));
      }
    },
  );

  testWidgets(
    'sidebar switches across 6 open conversations and named drafts, and long-press actions switch surface or close tab only',
    (tester) async {
      final now = DateTime.utc(2026, 11, 21, 7, 0);
      final conv1 = AgentConversation(
        id: 'codex-1',
        agent: 'codex',
        title: 'Remember the code Cedar-1A',
        cwd: '/repo/app',
        status: 'running',
        updatedAt: now,
      );
      final conv2 = AgentConversation(
        id: 'ag-1',
        agent: 'antigravity',
        title: 'Birch-2B',
        cwd: '/repo/app',
        status: 'idle',
        updatedAt: now,
      );
      final conv3 = AgentConversation(
        id: 'claude-1',
        agent: 'claude',
        title: 'Maple-3C',
        cwd: '/repo/app',
        status: 'running',
        updatedAt: now,
      );
      final conv4 = AgentConversation(
        id: 'codex-2',
        agent: 'codex',
        title: 'Spruce-5E',
        cwd: '/repo/app',
        status: 'waiting',
        updatedAt: now,
      );
      final conv6Larch = AgentConversation(
        id: 'ag-larch',
        agent: 'antigravity',
        title: 'Larch-4N',
        cwd: '/repo/app',
        status: 'running',
        updatedAt: now,
      );

      final backend = _SidebarAgentBackend(
        agents: const [
          AgentConversationAgent(id: 'dsh', chat: true, cli: false),
          AgentConversationAgent(id: 'claude', models: ['sonnet'], chat: true, cli: true),
          AgentConversationAgent(id: 'codex', models: ['gpt-5'], chat: true, cli: true),
          AgentConversationAgent(id: 'antigravity', models: ['gemini'], chat: true, cli: true),
        ],
        historyRows: [conv1, conv2, conv3, conv4, conv6Larch],
      );

      final (_, container) = await _pumpSidebar(
        tester,
        backend: backend,
        surfaceSize: const Size(1280, 800),
        initiallyOpen: false,
        prefs: const {LayoutPrefsController.sidebarKey: true, LayoutPrefsController.panelKey: false},
      );
      final wb = container.read(agentWorkbenchProvider.notifier);

      final k1 = wb.open(conv1);
      final k2 = wb.open(conv2);
      final claudeKey = wb.open(conv3, surface: 'cli');
      wb.open(conv4);
      final k6 = wb.open(conv6Larch);
      final namedDraftKey = wb.newDraft(
        const AgentConversationAgent(id: 'dsh', chat: true),
        displayName: 'Native reviewer',
      );
      await _settle(tester);

      final sidebar = find.byKey(const ValueKey('persistent-sidebar'));
      expect(
        find.descendant(
          of: find.descendant(
            of: sidebar,
            matching: find.byKey(MixedConversationList.externalTileKey('tab:$namedDraftKey')),
          ),
          matching: find.text('Native reviewer'),
        ),
        findsOneWidget,
      );

      // Tap 6th external conversation (Larch-4N) in sidebar -> activates k6 and renders its header.
      final larchRow = find.descendant(
        of: sidebar,
        matching: find.byKey(MixedConversationList.externalTileKey('tab:$k6')),
      );
      await tester.tap(larchRow);
      await _settle(tester);
      expect(container.read(agentWorkbenchProvider).activeKey, k6);
      expect(
        find.descendant(
          of: find.byKey(AgentConversationView.headerKey('antigravity')),
          matching: find.text('Larch-4N'),
        ),
        findsOneWidget,
      );

      // Tap earlier same-provider tab (Birch-2B) -> header updates immediately to Birch-2B.
      await tester.tap(
        find.descendant(of: sidebar, matching: find.byKey(MixedConversationList.externalTileKey('tab:$k2'))),
      );
      await _settle(tester);
      expect(container.read(agentWorkbenchProvider).activeKey, k2);
      expect(
        find.descendant(
          of: find.byKey(AgentConversationView.headerKey('antigravity')),
          matching: find.text('Birch-2B'),
        ),
        findsOneWidget,
      );

      // Tap first external tab (Cedar-1A).
      await tester.tap(
        find.descendant(of: sidebar, matching: find.byKey(MixedConversationList.externalTileKey('tab:$k1'))),
      );
      await _settle(tester);
      expect(container.read(agentWorkbenchProvider).activeKey, k1);

      // Tap native DSH session row -> activates native session and unmounts external AgentConversationView.
      final conversationScroll = find.descendant(
        of: find.byKey(const ValueKey('mixed-all')),
        matching: find.byType(Scrollable),
      );
      final nativeRow = find.descendant(of: sidebar, matching: find.widgetWithText(SessionTile, 'Normal DSH Chat'));
      await tester.scrollUntilVisible(nativeRow, 80, scrollable: conversationScroll);
      await tester.tap(nativeRow);
      await _settle(tester);
      expect(container.read(currentSessionProvider), 's-normal');
      expect(find.byType(AgentConversationView), findsNothing);

      // Long-press Claude CLI tab row in sidebar -> opens action sheet to switch surface to Chat and close tab only.
      final claudeRow = find.descendant(
        of: sidebar,
        matching: find.byKey(MixedConversationList.externalTileKey('tab:$claudeKey')),
      );
      await tester.scrollUntilVisible(claudeRow, -80, scrollable: conversationScroll);
      await tester.longPress(claudeRow);
      await _settle(tester);
      expect(find.byKey(MixedConversationList.actionSheetKey), findsOneWidget);
      expect(find.byKey(MixedConversationList.actionSwitchChatKey), findsOneWidget);
      await tester.tap(find.byKey(MixedConversationList.actionSwitchChatKey));
      await _settle(tester);
      expect(container.read(agentWorkbenchProvider).activeKey, claudeKey);
      expect(container.read(agentWorkbenchProvider).activeTab?.surface, 'chat');

      // Long-press again -> Close tab removes ONLY the workbench tab (running host conversation remains untouched).
      await tester.longPress(claudeRow);
      await _settle(tester);
      expect(find.byKey(MixedConversationList.actionSwitchCliKey), findsOneWidget);
      await tester.tap(find.byKey(MixedConversationList.actionCloseTabKey));
      await _settle(tester);
      expect(container.read(agentWorkbenchProvider).tabs.map((t) => t.key), isNot(contains(claudeKey)));
      expect(backend.historyRows.any((c) => c.id == conv3.id && c.status == 'running'), isTrue);
    },
  );

  testWidgets(
    'cross-workspace external tab with non-placeholder title resolves authoritative host Idle status over stale Running in sidebar',
    (tester) async {
      final now = DateTime.utc(2026, 11, 22, 7, 30);
      final staleRunning = AgentConversation(
        id: 'ext-claude-cross-ws',
        agent: 'claude',
        title: 'Audit Auth Guard',
        cwd: '/repo/app',
        status: 'running',
        updatedAt: now,
        canResume: true,
      );
      final authoritativeIdle = AgentConversation(
        id: 'ext-claude-cross-ws',
        agent: 'claude',
        title: 'Audit Auth Guard',
        cwd: '/repo/app',
        status: 'idle',
        updatedAt: now.add(const Duration(minutes: 1)),
        canResume: true,
      );
      final backend = _SidebarAgentBackend(
        agents: const [AgentConversationAgent(id: 'claude', chat: true, cli: true)],
        historyRows: [authoritativeIdle],
      );

      await tester.pumpWidget(
        goldenApp(
          brightness: Brightness.light,
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) {
                final tabs = ref.watch(agentWorkbenchProvider.select((w) => w.tabs));
                return MixedConversationList(
                  onOpenNative: (_) {},
                  onLongPressNative: (_) {},
                  onCloseDrawer: () {},
                  localTabs: tabs,
                  historyById: const {},
                  now: now,
                );
              },
            ),
          ),
          overrides: [
            agentConversationBackendProvider.overrideWithValue(backend),
            selectedWorkspaceProvider.overrideWithValue(
              const Workspace(workspaceId: 'ws-other', title: 'Other', path: '/repo/other-ws', sessionIds: []),
            ),
          ],
        ),
      );
      await _settle(tester);
      final container = ProviderScope.containerOf(tester.element(find.byType(MixedConversationList)));
      final key = container.read(agentWorkbenchProvider.notifier).open(staleRunning);
      await _settle(tester);

      final tile = find.byKey(MixedConversationList.externalTileKey('tab:$key'));
      expect(tile, findsOneWidget);
      expect(find.descendant(of: tile, matching: find.byType(StatusDot)), findsNothing);
    },
  );

  testWidgets(
    'MixedConversationList openExternal catches DshClosedException on stale owner and shows SnackBar without closing drawer',
    (tester) async {
      final now = DateTime.utc(2026, 11, 22, 6, 0);
      final staleConv = AgentConversation(
        id: 'ext-stale-1',
        agent: 'claude',
        title: 'Stale External Row',
        cwd: '/repo/app',
        status: 'running',
        updatedAt: now,
      );
      var closed = 0;
      await tester.pumpWidget(
        goldenApp(
          brightness: Brightness.light,
          home: Scaffold(
            body: MixedConversationList(
              onOpenNative: (_) {},
              onLongPressNative: (_) {},
              onCloseDrawer: () => closed++,
              localTabs: const [],
              historyById: {staleConv.id: staleConv},
              now: now,
            ),
          ),
          overrides: [
            agentWorkbenchProvider.overrideWith(_ThrowingOpenExternalWorkbench.new),
            agentConversationCatalogProvider.overrideWith((_) async => const [AgentConversationAgent(id: 'claude')]),
          ],
        ),
      );
      await _settle(tester);

      final tile = find.byKey(MixedConversationList.externalTileKey('conv:${staleConv.id}'));
      expect(tile, findsOneWidget);
      await tester.tap(tile);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(tester.takeException(), isNull);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(closed, 0);
    },
  );

  test(
    'agentDraftSnippet and agentConversationDisplayTitle handle empty, whitespace, multiline, and unicode bounds',
    () {
      final l10n = AppLocale.l10n;
      expect(agentDraftSnippet(null), isNull);
      expect(agentDraftSnippet(''), isNull);
      expect(agentDraftSnippet('   \n\t\r\n  '), isNull);
      expect(
        agentDraftSnippet('\n  \n  Fix   login   timeout \t now \nSecond line\nThird line'),
        'Fix login timeout now',
      );

      final emojiBoundary = '${'a' * 119}🙂extra';
      expect(agentDraftSnippet(emojiBoundary), '${'a' * 119}🙂');

      // Empty/whitespace drafts retain appropriate fallback titles.
      expect(agentConversationDisplayTitle(agent: 'codex', draft: '  \n\t ', l10n: l10n), 'Codex · 草稿');
      expect(agentConversationDisplayTitle(agent: 'dsh', draft: '   ', l10n: l10n), '新对话');
      // Typed unnamed draft uses the bounded first non-empty line snippet.
      expect(
        agentConversationDisplayTitle(agent: 'codex', draft: '\n  Refactor parser\nmore lines', l10n: l10n),
        'Refactor parser',
      );
      // Named profile retains its displayName as primary title even when draft text exists.
      expect(
        agentConversationDisplayTitle(
          agent: 'codex',
          displayName: 'Security Reviewer',
          draft: 'Audit OAuth callback',
          l10n: l10n,
        ),
        'Security Reviewer',
      );
    },
  );

  testWidgets(
    'sidebar distinguishes two pending Codex drafts, restores each draft on selection, and handles multiline/whitespace and semantics',
    (tester) async {
      final semantics = tester.ensureSemantics();
      const codexAgent = AgentConversationAgent(id: 'codex', models: ['gpt-5'], chat: true, cli: true);
      final backend = _SidebarAgentBackend(
        agents: const [
          AgentConversationAgent(id: 'dsh', chat: true, cli: false),
          codexAgent,
        ],
      );

      final (_, container) = await _pumpSidebar(
        tester,
        backend: backend,
        surfaceSize: const Size(360, 780),
        textScale: 1.3,
      );
      final wb = container.read(agentWorkbenchProvider.notifier);

      final draft1 = wb.newDraft(codexAgent, cwd: '/repo/app');
      final draft2 = wb.newDraft(codexAgent, cwd: '/repo/app');
      await _settle(tester);

      Finder tile(String key) => find.byKey(MixedConversationList.externalTileKey('tab:$key'));

      // Initially both empty drafts show the generic fallback label.
      expect(find.descendant(of: tile(draft1), matching: find.text('Codex · 草稿')), findsOneWidget);
      expect(find.descendant(of: tile(draft2), matching: find.text('Codex · 草稿')), findsOneWidget);

      // Whitespace-only draft retains the fallback; multiline draft shows a bounded single-line snippet.
      wb.setDraft(draft1, '   \n\t  ');
      wb.setDraft(draft2, '\n  \n  Refactor   parser   pipeline \nsecond line detail');
      await _settle(tester);

      expect(find.descendant(of: tile(draft1), matching: find.text('Codex · 草稿')), findsOneWidget);
      expect(find.descendant(of: tile(draft2), matching: find.text('Refactor parser pipeline')), findsOneWidget);
      expect(find.descendant(of: tile(draft2), matching: find.textContaining('second line')), findsNothing);

      // Now type a distinct draft in draft1 -> both pending Codex drafts are clearly distinguished.
      wb.setDraft(draft1, 'Fix auth race condition');
      await _settle(tester);

      expect(find.descendant(of: tile(draft1), matching: find.text('Fix auth race condition')), findsOneWidget);
      expect(find.descendant(of: tile(draft2), matching: find.text('Refactor parser pipeline')), findsOneWidget);
      expect(find.descendant(of: tile(draft1), matching: find.text('草稿')), findsOneWidget);
      expect(find.descendant(of: tile(draft2), matching: find.text('草稿')), findsOneWidget);
      expect(find.byKey(const ValueKey('agent-conversation-tab-bar')), findsNothing);

      // Verify accessibility semantics retain provider identity, snippet, draft status, and active state.
      expect(tester.getSemantics(tile(draft1)).label, contains('Codex，Fix auth race condition，草稿'));
      expect(tester.getSemantics(tile(draft2)).label, contains('Codex，Refactor parser pipeline，草稿'));
      expect(tester.getSemantics(tile(draft2)), isSemantics(isSelected: true));
      expect(tester.getSemantics(tile(draft1)), isSemantics(isSelected: false));

      // Tap draft1 in sidebar -> activates draft1, closes drawer, and restores draft1's exact text in composer.
      await tester.tap(tile(draft1));
      await _settle(tester);
      expect(container.read(agentWorkbenchProvider).activeKey, draft1);
      final composerFinder = find.byKey(AgentConversationView.composerKey);
      expect(composerFinder, findsOneWidget);
      expect(tester.widget<TextField>(composerFinder).controller!.text, 'Fix auth race condition');

      // Open drawer and tap draft2 -> activates draft2 and restores draft2's full multiline draft in composer.
      await tester.tap(find.byKey(AgentConversationView.drawerButtonKey));
      await _settle(tester);
      expect(tester.getSemantics(tile(draft1)), isSemantics(isSelected: true));
      await tester.tap(tile(draft2));
      await _settle(tester);
      expect(container.read(agentWorkbenchProvider).activeKey, draft2);
      expect(
        tester.widget<TextField>(composerFinder).controller!.text,
        '\n  \n  Refactor   parser   pipeline \nsecond line detail',
      );

      // Reopen drawer, long-press draft1, and close tab only -> draft2 remains intact.
      await tester.tap(find.byKey(AgentConversationView.drawerButtonKey));
      await _settle(tester);
      await tester.longPress(tile(draft1));
      await _settle(tester);
      expect(find.byKey(MixedConversationList.actionSheetKey), findsOneWidget);
      await tester.tap(find.byKey(MixedConversationList.actionCloseTabKey));
      await _settle(tester);
      expect(tile(draft1), findsNothing);
      expect(find.descendant(of: tile(draft2), matching: find.text('Refactor parser pipeline')), findsOneWidget);
      expect(tester.takeException(), isNull);
      semantics.dispose();
    },
  );

  testWidgets(
    'named profile drafts retain profile title with snippet subtitle, native DSH drafts resolve safely, and readOnly/workspace rules hold',
    (tester) async {
      final semantics = tester.ensureSemantics();
      const codexAgent = AgentConversationAgent(id: 'codex', models: ['gpt-5'], chat: true, cli: true);
      const dshAgent = AgentConversationAgent(id: 'dsh', chat: true, cli: false);
      final backend = _SidebarAgentBackend(agents: const [dshAgent, codexAgent]);

      final now = DateTime.utc(2026, 11, 22, 8, 0);
      var readOnly = false;
      late StateSetter setHostState;

      await tester.pumpWidget(
        goldenApp(
          brightness: Brightness.light,
          home: StatefulBuilder(
            builder: (context, setState) {
              setHostState = setState;
              return MediaQuery(
                data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.6)),
                child: Scaffold(
                  body: SizedBox(
                    width: 280,
                    child: Consumer(
                      builder: (context, ref, _) {
                        final tabs = ref.watch(agentWorkbenchProvider.select((w) => w.tabs));
                        return MixedConversationList(
                          onOpenNative: (_) {},
                          onLongPressNative: (_) {},
                          onCloseDrawer: () {},
                          localTabs: tabs,
                          historyById: const {},
                          now: now,
                          readOnly: readOnly,
                        );
                      },
                    ),
                  ),
                ),
              );
            },
          ),
          overrides: [agentConversationBackendProvider.overrideWithValue(backend)],
        ),
      );
      await _settle(tester);

      final container = ProviderScope.containerOf(tester.element(find.byType(MixedConversationList)));
      final wb = container.read(agentWorkbenchProvider.notifier);

      // Two drafts launched from the same named profile are distinguished by their draft snippet subtitles.
      final named1 = wb.newDraft(codexAgent, displayName: 'Security Auditor', cwd: '/repo/A');
      final named2 = wb.newDraft(codexAgent, displayName: 'Security Auditor', cwd: '/repo/A');
      wb.setDraft(named1, 'Audit OAuth callback');
      wb.setDraft(named2, 'Check CSRF token\nextra line');

      // Native DSH draft tab resolves live composer text from draftStoreProvider ('new:<tabKey>')
      // while ignoring any unscoped global 'new' key.
      final dshDraft = wb.newDraft(dshAgent, cwd: '/repo/A');
      final dshEmpty = wb.newDraft(dshAgent, cwd: '/repo/B');
      container.read(draftStoreProvider.notifier).save('new', 'Unscoped global draft must not leak', const []);
      container.read(draftStoreProvider.notifier).save('new:$dshDraft', 'Inspect PRoot startup log', const []);
      await _settle(tester);

      Finder tile(String key) => find.byKey(MixedConversationList.externalTileKey('tab:$key'));

      expect(find.descendant(of: tile(named1), matching: find.text('Security Auditor')), findsOneWidget);
      expect(find.descendant(of: tile(named1), matching: find.text('Audit OAuth callback')), findsOneWidget);
      expect(find.descendant(of: tile(named2), matching: find.text('Security Auditor')), findsOneWidget);
      expect(find.descendant(of: tile(named2), matching: find.text('Check CSRF token')), findsOneWidget);
      expect(tester.getSemantics(tile(named1)).label, contains('Codex，Security Auditor，Audit OAuth callback，草稿'));

      expect(find.descendant(of: tile(dshDraft), matching: find.text('Inspect PRoot startup log')), findsOneWidget);
      expect(find.descendant(of: tile(dshEmpty), matching: find.text('新对话')), findsOneWidget);
      expect(find.text('Unscoped global draft must not leak'), findsNothing);
      expect(tester.takeException(), isNull);

      // In readOnly mode, draft snippets are suppressed and rows fall back to profile/default labels.
      setHostState(() => readOnly = true);
      await _settle(tester);
      expect(find.descendant(of: tile(named1), matching: find.text('Security Auditor')), findsOneWidget);
      expect(find.text('Audit OAuth callback'), findsNothing);
      expect(find.text('Check CSRF token'), findsNothing);
      expect(find.text('Inspect PRoot startup log'), findsNothing);
      expect(find.descendant(of: tile(dshDraft), matching: find.text('新对话')), findsOneWidget);

      // Switching active host scopes out the previous host's workbench drafts and draftStore keys.
      setHostState(() => readOnly = false);
      await _settle(tester);
      expect(find.text('Audit OAuth callback'), findsOneWidget);
      container.read(activeHostProvider.notifier).select(const HostRef.ssh('other-host'));
      await _settle(tester);
      expect(find.text('Audit OAuth callback'), findsNothing);
      expect(find.text('Inspect PRoot startup log'), findsNothing);
      expect(tester.takeException(), isNull);
      semantics.dispose();
    },
  );
}

class _ThrowingOpenExternalWorkbench extends AgentWorkbenchController {
  @override
  String open(AgentConversation conversation, {String surface = 'chat'}) {
    throw const DshClosedException('Conversation history owner changed');
  }
}
