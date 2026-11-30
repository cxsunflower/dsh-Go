import 'dart:ui' show Tristate;

import 'package:dsh_app/state/adaptive_layout_state.dart';
import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/drawer_view_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/shell/drawer/agent_activity_view.dart';
import 'package:dsh_app/ui/shell/drawer/agent_history_view.dart';
import 'package:dsh_app/ui/shell/drawer/agent_projects_view.dart';
import 'package:dsh_app/ui/shell/drawer/agent_sidebar_widgets.dart';
import 'package:dsh_app/ui/shell/drawer/drawer_filter_bar.dart';
import 'package:dsh_app/ui/shell/drawer/selection_bars.dart';
import 'package:dsh_app/ui/shell/drawer/sidebar_navigation.dart';
import 'package:dsh_app/ui/shell/home_shell.dart';
import 'package:dsh_app/ui/shell/session_search_page.dart';
import 'package:dsh_app/ui/shell/sessions_drawer.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_app/ui/workspace/workspace_switcher.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';
import '../support/english_preview.dart';
import '../workspace/support.dart';

class _NavAgentBackend implements AgentConversationBackend {
  _NavAgentBackend({this.agents, this.historyRows = const []});

  final List<AgentConversationAgent>? agents;
  final List<AgentConversation> historyRows;

  @override
  Future<List<AgentConversationAgent>?> catalog() async => agents;

  @override
  Future<AgentConversationPage> history(AgentHistoryQuery query) async => AgentConversationPage(
        conversations: [
          for (final row in historyRows)
            if ((query.cwd == null || row.cwd == query.cwd) && (query.agent == null || row.agent == query.agent)) row,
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
  }) =>
      throw UnimplementedError();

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
  Future<void> delete(String id, {required String requestId}) => throw UnimplementedError();

  @override
  Future<List<CollaborationItem>> transcript(String id) async => const [];
}

class _TestIdentityController extends Notifier<ReadListIdentity?> {
  _TestIdentityController(this.initial);

  final ReadListIdentity? initial;

  @override
  ReadListIdentity? build() => initial;

  void set(ReadListIdentity? next) => state = next;
}

final _testIdentityProvider = NotifierProvider<_TestIdentityController, ReadListIdentity?>(
  () => _TestIdentityController(null),
);

class _TestCountController extends Notifier<int> {
  _TestCountController(this.initial);

  final int initial;

  @override
  int build() => initial;

  void set(int next) => state = next;
}

final _testActivityCountProvider = NotifierProvider<_TestCountController, int>(
  () => _TestCountController(0),
);

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump(const Duration(milliseconds: 350));
}

Future<(FakeWorkspaceHost, ProviderContainer)> _pumpDrawer(
  WidgetTester tester, {
  required _NavAgentBackend backend,
  int initialActivityCount = 0,
  ReadListIdentity? initialIdentity,
  Size surfaceSize = const Size(390, 844),
  double textScale = 1.0,
  Brightness brightness = Brightness.light,
  bool english = false,
  bool initiallyOpen = true,
  Map<String, Object> prefs = const {},
}) async {
  SharedPreferences.setMockInitialValues(prefs);
  final host = FakeWorkspaceHost(folders: ['/repo/app', '/repo/docs']);
  final now = DateTime(DateTime.now().year, DateTime.now().month, DateTime.now().day, 10, 0);
  host.seedSession('s1', 'App Lead', now, running: true);
  host.seedSession('s2', 'Docs Note', now.subtract(const Duration(minutes: 5)));
  host.seedWorkspace('/repo/app', title: 'app', sessionIds: ['s1']);
  host.seedWorkspace('/repo/docs', title: 'docs', sessionIds: ['s2']);

  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = surfaceSize;
  addTearDown(tester.view.reset);

  if (english) {
    useEnglish();
  }

  Widget home = HomeShell(chatBuilder: (_) => const SizedBox.expand(), initiallyOpen: initiallyOpen);
  if (english) {
    home = inEnglish(home);
  }

  final identity = initialIdentity ?? const ReadListIdentity('id-local-1');

  await tester.pumpWidget(
    goldenApp(
      brightness: brightness,
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
          child: home,
        ),
      ),
      overrides: [
        ...workspaceOverrides(host, prefs: const WorkspacePrefs(loaded: true), current: 's1'),
        agentConversationBackendProvider.overrideWithValue(backend),
        _testIdentityProvider.overrideWith(() => _TestIdentityController(identity)),
        readListIdentityProvider.overrideWith((ref) => ref.watch(_testIdentityProvider)),
        _testActivityCountProvider.overrideWith(() => _TestCountController(initialActivityCount)),
        agentActivityCountProvider.overrideWith((ref) => ref.watch(_testActivityCountProvider)),
      ],
    ),
  );
  await _settle(tester);

  final container = ProviderScope.containerOf(tester.element(find.byType(HomeShell)));
  final client = container.read(activeConnectionProvider).value?.client;
  if (client != null) addTearDown(client.close);
  return (host, container);
}

const _defaultAgents = [
  AgentConversationAgent(id: 'dsh', chat: true, cli: false),
  AgentConversationAgent(id: 'claude', models: ['sonnet'], chat: true, cli: true),
  AgentConversationAgent(id: 'codex', models: ['gpt-5'], chat: true, cli: true),
];

void main() {
  testWidgets('default conversation mode, bell target/semantics/badge cap, and legacy host hiding', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      // Legacy host (catalog == null) hides SidebarNavigationHeader completely.
      await _pumpDrawer(tester, backend: _NavAgentBackend(agents: null), initialActivityCount: 4);
      expect(find.byKey(SidebarNavigationHeader.headerKey), findsNothing);
      expect(find.byKey(AgentSidebarModeBar.barKey), findsNothing);
      expect(find.byType(SessionSearchBar), findsOneWidget);
      expect(find.byType(NewChatButton), findsOneWidget);
      expect(find.byType(IdentityBar), findsOneWidget);

      // Multi-agent host defaults to Conversations -> Open with single search & bottom host controls.
      final (_, container) = await _pumpDrawer(
        tester,
        backend: _NavAgentBackend(agents: _defaultAgents),
        initialActivityCount: 0,
      );
      expect(find.byKey(SidebarNavigationHeader.headerKey), findsOneWidget);
      expect(find.byKey(AgentSidebarModeBar.barKey), findsOneWidget);
      expect(find.byType(SessionSearchBar), findsOneWidget);
      expect(find.byType(WorkspaceSwitcher), findsOneWidget);
      expect(find.byType(DrawerFilterBar), findsOneWidget);
      expect(find.byType(NewChatButton), findsOneWidget);
      expect(find.byType(IdentityBar), findsOneWidget);
      expect(find.byType(AgentProjectsView), findsNothing);
      expect(find.byType(AgentActivityView), findsNothing);

      // Bell is a real icon with >=48dp target, toggled=false, zero hides badge.
      final bell = find.byKey(SidebarNavigationHeader.activityBellKey);
      expect(bell, findsOneWidget);
      final bellSize = tester.getSize(bell);
      expect(bellSize.width, greaterThanOrEqualTo(48));
      expect(bellSize.height, greaterThanOrEqualTo(48));
      expect(find.descendant(of: bell, matching: find.byIcon(AppIcons.notifications)), findsOneWidget);
      expect(find.byKey(SidebarNavigationHeader.activityBadgeKey), findsNothing);
      final zeroSemantics = tester.getSemantics(bell);
      expect(zeroSemantics.label, '动态');
      expect(zeroSemantics.flagsCollection.isToggled, Tristate.isFalse);

      // Positive count shows exact badge and accessible count.
      container.read(_testActivityCountProvider.notifier).set(7);
      await _settle(tester);
      final badge = find.byKey(SidebarNavigationHeader.activityBadgeKey);
      expect(badge, findsOneWidget);
      expect(find.descendant(of: badge, matching: find.text('7')), findsOneWidget);
      expect(tester.getSemantics(bell).label, '动态，7 项');

      // Count > 99 caps visual badge at 99+ while semantics announces actual uncapped count.
      container.read(_testActivityCountProvider.notifier).set(128);
      await _settle(tester);
      expect(find.descendant(of: badge, matching: find.text('99+')), findsOneWidget);
      expect(tester.getSemantics(bell).label, '动态，128 项');

      // Returning to zero hides badge again.
      container.read(_testActivityCountProvider.notifier).set(0);
      await _settle(tester);
      expect(find.byKey(SidebarNavigationHeader.activityBadgeKey), findsNothing);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('bell toggle restores Conversations/History and Projects with expansion preserved', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      final now = DateTime.now().toUtc();
      await _pumpDrawer(
        tester,
        backend: _NavAgentBackend(
          agents: _defaultAgents,
          historyRows: [
            AgentConversation(
              id: 'c-codex-1',
              agent: 'codex',
              title: 'Audit sidebar nav',
              cwd: '/repo/docs',
              status: 'idle',
              updatedAt: now,
            ),
          ],
        ),
        initialActivityCount: 3,
      );

      final bell = find.byKey(SidebarNavigationHeader.activityBellKey);
      final search = find.byType(SessionSearchBar);
      final searchRectInitial = tester.getRect(search);

      // Switch to History inside Conversations.
      await tester.tap(find.byKey(SidebarNavigationHeader.historyKey));
      await _settle(tester);
      expect(find.byType(AgentHistoryView), findsOneWidget);

      // Tap bell -> opens Activity; bell switches to toggled/filled icon and clears segment selection.
      await tester.tap(bell);
      await _settle(tester);
      expect(find.byType(AgentActivityView), findsOneWidget);
      expect(find.byType(AgentHistoryView), findsNothing);
      expect(find.byType(WorkspaceSwitcher), findsNothing);
      expect(find.byType(SessionSearchBar), findsOneWidget);
      expect(tester.getRect(search), searchRectInitial);
      expect(find.descendant(of: bell, matching: find.byIcon(AppIcons.notificationsOn)), findsOneWidget);
      expect(tester.getSemantics(bell).flagsCollection.isToggled, Tristate.isTrue);
      expect(
        tester.getSemantics(find.byKey(SidebarNavigationHeader.openKey)).flagsCollection.isSelected,
        Tristate.isFalse,
      );
      expect(
        tester.getSemantics(find.byKey(SidebarNavigationHeader.historyKey)).flagsCollection.isSelected,
        Tristate.isFalse,
      );
      expect(
        tester.getSemantics(find.byKey(SidebarNavigationHeader.projectsKey)).flagsCollection.isSelected,
        Tristate.isFalse,
      );

      // Tap bell again -> restores Conversations WITH History selection!
      await tester.tap(bell);
      await _settle(tester);
      expect(find.byType(AgentActivityView), findsNothing);
      expect(find.byType(AgentHistoryView), findsOneWidget);
      expect(tester.getSemantics(bell).flagsCollection.isToggled, Tristate.isFalse);
      expect(
        tester.getSemantics(find.byKey(SidebarNavigationHeader.historyKey)).flagsCollection.isSelected,
        Tristate.isTrue,
      );

      // Switch to Projects.
      await tester.tap(find.byKey(SidebarNavigationHeader.projectsKey));
      await _settle(tester);
      expect(find.byType(AgentProjectsView), findsOneWidget);
      expect(find.byType(WorkspaceSwitcher), findsNothing);
      final bellRectInProjects = tester.getRect(bell);

      // Expand the second workspace (`docs`, ws-2) in Projects view and verify its row appears.
      final docsHeader = find.byKey(AgentProjectsView.workspaceHeaderKey('ws-2'));
      expect(docsHeader, findsOneWidget);
      await tester.tap(docsHeader);
      await _settle(tester);
      expect(find.text('Docs Note'), findsOneWidget);

      // Toggle Activity on (bell stays at exact same rect!), then off -> returns to Projects with `docs` still expanded!
      await tester.tap(bell);
      await _settle(tester);
      expect(find.byType(AgentActivityView), findsOneWidget);
      expect(find.byType(AgentProjectsView), findsNothing);
      expect(tester.getRect(bell), bellRectInProjects);

      await tester.tap(bell);
      await _settle(tester);
      expect(find.byType(AgentProjectsView), findsOneWidget);
      expect(find.text('Docs Note'), findsOneWidget);

      // From Activity, tapping Open directly closes Activity and lands on Open.
      await tester.tap(bell);
      await _settle(tester);
      expect(find.byType(AgentActivityView), findsOneWidget);
      await tester.tap(find.byKey(SidebarNavigationHeader.openKey));
      await _settle(tester);
      expect(find.byType(AgentActivityView), findsNothing);
      expect(find.byType(DrawerFilterBar), findsOneWidget);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('navigation state and History selection reset on host switch and identity change', (tester) async {
    final (_, container) = await _pumpDrawer(
      tester,
      backend: _NavAgentBackend(agents: _defaultAgents),
      initialActivityCount: 2,
      initialIdentity: const ReadListIdentity('id-1'),
    );

    // Set History + Activity open on identity id-1.
    await tester.tap(find.byKey(SidebarNavigationHeader.historyKey));
    await _settle(tester);
    await tester.tap(find.byKey(SidebarNavigationHeader.activityBellKey));
    await _settle(tester);
    expect(container.read(sidebarNavigationProvider).activityOpen, isTrue);
    expect(container.read(agentSidebarModeProvider), AgentSidebarMode.history);

    // Identity changes on the SAME host -> resets both navigation and History selection to default Open.
    container.read(_testIdentityProvider.notifier).set(const ReadListIdentity('id-2'));
    await _settle(tester);
    expect(container.read(sidebarNavigationProvider), const SidebarNavigationState());
    expect(container.read(agentSidebarModeProvider), AgentSidebarMode.open);
    expect(find.byType(AgentActivityView), findsNothing);
    expect(find.byType(AgentHistoryView), findsNothing);

    // Switch to Projects, then change activeHostProvider -> resets to default Conversations.
    await tester.tap(find.byKey(SidebarNavigationHeader.projectsKey));
    await _settle(tester);
    expect(container.read(sidebarNavigationProvider).showingProjects, isTrue);
    container.read(activeHostProvider.notifier).select(const HostRef.ssh('host-b'));
    await _settle(tester);
    expect(container.read(sidebarNavigationProvider), const SidebarNavigationState());
  });

  testWidgets('selection mode hides navigation bar and keeps multi-select flows intact', (tester) async {
    final (_, container) = await _pumpDrawer(
      tester,
      backend: _NavAgentBackend(agents: _defaultAgents),
      initialActivityCount: 1,
    );

    container.read(drawerSelectionProvider.notifier).start('s1');
    await _settle(tester);
    expect(find.byType(DrawerSelectionHeader), findsOneWidget);
    expect(find.byType(SelectionActionBar), findsOneWidget);
    expect(find.byKey(SidebarNavigationHeader.headerKey), findsNothing);
    expect(find.byKey(AgentSidebarModeBar.barKey), findsNothing);

    container.read(drawerSelectionProvider.notifier).end();
    await _settle(tester);
    expect(find.byKey(SidebarNavigationHeader.headerKey), findsOneWidget);
    expect(find.byKey(AgentSidebarModeBar.barKey), findsOneWidget);
  });

  testWidgets('wide persistent sidebar supports Conversations, Projects, and Activity cleanly', (tester) async {
    await _pumpDrawer(
      tester,
      backend: _NavAgentBackend(agents: _defaultAgents),
      initialActivityCount: 5,
      surfaceSize: const Size(1280, 800),
      initiallyOpen: false,
      prefs: const {
        LayoutPrefsController.sidebarKey: true,
        LayoutPrefsController.panelKey: false,
      },
    );

    final sidebar = find.byKey(const ValueKey('persistent-sidebar'));
    expect(sidebar, findsOneWidget);
    expect(find.descendant(of: sidebar, matching: find.byKey(SidebarNavigationHeader.headerKey)), findsOneWidget);
    expect(find.descendant(of: sidebar, matching: find.byType(SessionSearchBar)), findsOneWidget);
    expect(find.descendant(of: sidebar, matching: find.byType(IdentityBar)), findsOneWidget);

    await tester.tap(find.descendant(of: sidebar, matching: find.byKey(SidebarNavigationHeader.projectsKey)));
    await _settle(tester);
    expect(find.descendant(of: sidebar, matching: find.byType(AgentProjectsView)), findsOneWidget);

    final bell = find.descendant(of: sidebar, matching: find.byKey(SidebarNavigationHeader.activityBellKey));
    await tester.tap(bell);
    await _settle(tester);
    expect(find.descendant(of: sidebar, matching: find.byType(AgentActivityView)), findsOneWidget);

    await tester.tap(bell);
    await _settle(tester);
    expect(find.descendant(of: sidebar, matching: find.byType(AgentProjectsView)), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('compact width and large text in English dark mode have no overflow and valid 48dp bell semantics', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      await _pumpDrawer(
        tester,
        backend: _NavAgentBackend(agents: _defaultAgents),
        initialActivityCount: 120,
        surfaceSize: const Size(360, 780),
        textScale: 1.8,
        brightness: Brightness.dark,
        english: true,
      );

      expect(tester.takeException(), isNull);
      final bell = find.byKey(SidebarNavigationHeader.activityBellKey);
      expect(tester.getSize(bell).width, greaterThanOrEqualTo(48));
      expect(tester.getSize(bell).height, greaterThanOrEqualTo(48));
      expect(tester.getSemantics(bell).label, 'Activity, 120 items');
      expect(find.descendant(of: bell, matching: find.text('99+')), findsOneWidget);
      expect(find.text('Open'), findsOneWidget);
      expect(find.text('History'), findsOneWidget);
      expect(find.text('Projects'), findsOneWidget);

      await tester.tap(find.byKey(SidebarNavigationHeader.projectsKey));
      await _settle(tester);
      expect(tester.takeException(), isNull);

      await tester.tap(bell);
      await _settle(tester);
      expect(tester.takeException(), isNull);
    } finally {
      semantics.dispose();
    }
  });
}
