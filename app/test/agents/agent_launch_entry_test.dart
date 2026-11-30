// Tests for the mobile new-conversation launch sheet, entry points
// (NewChatButton, ChatScreen header +, home first-entry picker, system
// shortcuts), legacy host fallback, child session access, and HomeShell /
// standalone ChatScreen workbench mounting.

import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/links/launcher_entries.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/agents_state.dart';
import 'package:dsh_app/state/balance_state.dart';
import 'package:dsh_app/state/compose_inbox.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/models_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/agents/agent_conversation_view.dart';
import 'package:dsh_app/ui/agents/agent_launch_sheet.dart';
import 'package:dsh_app/ui/agents/agent_ui_preferences.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/empty_actions.dart';
import 'package:dsh_app/ui/chat/model_sheet.dart' show ModelChip;
import 'package:dsh_app/ui/chat/new_chat_options.dart';
import 'package:dsh_app/ui/common/list_page_row.dart';
import 'package:dsh_app/ui/shell/drawer/mixed_conversation_list.dart';
import 'package:dsh_app/ui/shell/home_shell.dart';
import 'package:dsh_app/ui/shell/sessions_drawer.dart';
import 'package:dsh_app/ui/shell/system_entry_host.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/composer_fakes.dart' show FakeRpcCarrier;
import '../chat/support/harness.dart' hide FakeSessions;
import '../shell/golden_harness.dart'
    show FakeCurrentSession, FakeRuntime, FakeSessions, FakeSettings, runningStatus, sampleSessions;

class _FakeBackend extends AgentConversationBackend {
  _FakeBackend({this.agents}) : super(DshClient(DshConnection(Uri.parse('http://127.0.0.1:9'))));

  final List<AgentConversationAgent>? agents;

  @override
  Future<List<AgentConversationAgent>?> catalog() async => agents;

  @override
  Future<AgentConversationPage> history(AgentHistoryQuery query) async =>
      const AgentConversationPage(conversations: []);

  @override
  Future<List<CollaborationItem>> transcript(String id) async => const [];
}

class _FakeWorkspaces extends WorkspacesController {
  _FakeWorkspaces(this.initial);
  final WorkspacesState initial;

  @override
  WorkspacesState build() => initial;
}

class _FakeWorkspacePrefs extends WorkspacePrefsController {
  _FakeWorkspacePrefs(this.initial);
  final WorkspacePrefs initial;

  @override
  WorkspacePrefs build() => initial;
}

class _FakeLauncherBridge extends LauncherBridge {
  final _entries = StreamController<LauncherEntry>.broadcast();

  @override
  Stream<LauncherEntry> get entries => _entries.stream;

  void emit(LauncherEntry entry) => _entries.add(entry);

  @override
  Future<bool> setRecent(List<RecentShortcut> recents) async => true;

  Future<void> close() => _entries.close();
}

const _multiAgents = <AgentConversationAgent>[
  AgentConversationAgent(id: 'dsh', chat: true, cli: false),
  AgentConversationAgent(
    id: 'claude',
    models: ['claude-sonnet-4-5', 'claude-opus-4-1'],
    model: 'claude-sonnet-4-5',
    theme: 'dark',
    chat: true,
    cli: true,
  ),
  AgentConversationAgent(
    id: 'codex',
    models: ['gpt-5.3-codex'],
    model: 'gpt-5.3-codex',
    chat: false,
    cli: true,
  ),
  AgentConversationAgent(
    id: 'antigravity',
    models: [],
    chat: true,
    cli: true,
  ),
];

const _chatOnlyAgents = <AgentConversationAgent>[
  AgentConversationAgent(id: 'dsh', chat: true, cli: false),
  AgentConversationAgent(id: 'claude', models: ['claude-sonnet-4-5'], chat: true, cli: false),
];

HostConnection _newChatHostConnection() {
  final carrier = FakeRpcCarrier({
    'agentPresets/list': (_) => {
      'presets': [
        {'id': 'standard', 'isDefault': true},
        {'id': 'minimal'},
      ],
    },
    'permissionPresets/catalog': (_) => {
      'options': [
        {'value': 'read-only', 'name': 'Read only'},
        {'value': 'workspace-write', 'name': 'Workspace write'},
      ],
      'defaultPreset': 'workspace-write',
    },
    'settings/describe': (_) => {'namespaces': <Object?>[]},
  });
  final client = DshClient.withCarrier(carrier, muxOptions: const MuxOptions(autoReconnect: false));
  addTearDown(client.close);
  return HostConnection(client: client, isLocal: true);
}

void main() {
  setUpAll(() async {
    await loadTestFonts();
    tipStart = (_) => 0;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('launch helpers', () {
    test('detects DSH vs external agents and legacy catalog', () {
      expect(isDshAgentId('dsh'), isTrue);
      expect(isDshAgentId(' DSH '), isTrue);
      expect(isDshAgentId('claude'), isFalse);

      expect(hasExternalAgents(null), isFalse);
      expect(hasExternalAgents(const []), isFalse);
      expect(hasExternalAgents(const [AgentConversationAgent(id: 'dsh')]), isFalse);
      expect(hasExternalAgents(_multiAgents), isTrue);

      expect(isExternalAgentTab(null), isFalse);
      expect(isExternalAgentTab(const AgentConversationTab(key: 'k1', agent: 'dsh')), isFalse);
      expect(isExternalAgentTab(const AgentConversationTab(key: 'k2', agent: 'claude')), isTrue);
    });

    test('only exposes surface choice and models actually reported by host', () {
      expect(hasLaunchSurfaceChoice(_multiAgents), isTrue);
      expect(hasLaunchSurfaceChoice(_chatOnlyAgents), isFalse);

      const cliOnly = AgentConversationAgent(id: 'codex', chat: false, cli: true);
      expect(resolveLaunchSurface(cliOnly, 'chat'), 'cli');
      expect(resolveLaunchSurface(cliOnly, 'cli'), 'cli');

      const chatOnly = AgentConversationAgent(id: 'dsh', chat: true, cli: false);
      expect(resolveLaunchSurface(chatOnly, 'cli'), 'chat');

      expect(
        realModelsForAgent(const AgentConversationAgent(id: 'claude', models: ['m1', 'm2', 'm1'], model: 'm3')),
        ['m1', 'm2', 'm3'],
      );
      expect(realModelsForAgent(const AgentConversationAgent(id: 'antigravity')), isEmpty);
    });
  });

  group('AgentLaunchSheet', () {
    testWidgets('one-tap row press closes sheet and opens agent immediately with workspace, surface, and independent model action', (
      tester,
    ) async {
      usePhoneView(tester);
      final workspace = Workspace(workspaceId: 'w1', title: 'dsh-Go', path: '/repo/dsh-Go', sessionIds: const []);
      await tester.pumpWidget(
        testApp(
          Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () => showAgentLaunchSheet(context),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
          overrides: [
            agentConversationBackendProvider.overrideWithValue(_FakeBackend(agents: _multiAgents)),
            workspacesProvider.overrideWith(
              () => _FakeWorkspaces(WorkspacesState(status: WorkspacesStatus.ready, workspaces: [workspace])),
            ),
            workspacePrefsProvider.overrideWith(
              () => _FakeWorkspacePrefs(const WorkspacePrefs(loaded: true, selected: 'w1')),
            ),
            modelCatalogProvider.overrideWith((_) async => testCatalog),
          ],
        ),
      );
      await pumpFrames(tester, 4);

      await tester.tap(find.text('open'));
      await pumpFrames(tester, 8);

      expect(find.byKey(AgentLaunchSheet.sheetKey), findsOneWidget);
      expect(find.byKey(AgentLaunchSheet.workspaceSubtitleKey), findsOneWidget);
      expect(find.text('dsh-Go'), findsOneWidget);
      expect(find.byKey(AgentLaunchSheet.surfacePickerKey), findsOneWidget);
      // Duplicate section heading '智能体' is omitted (sheet title is already '选择智能体').
      expect(find.text('智能体'), findsNothing);

      // Single-row ListPageRow roster geometry: one full-width ListPageRow per agent stacked vertically.
      for (final id in const ['dsh', 'claude', 'codex', 'antigravity']) {
        expect(tester.widget(find.byKey(AgentLaunchSheet.agentTileKey(id))), isA<ListPageRow>());
      }
      final dshRect = tester.getRect(find.byKey(AgentLaunchSheet.agentTileKey('dsh')));
      final claudeRect = tester.getRect(find.byKey(AgentLaunchSheet.agentTileKey('claude')));
      final codexRect = tester.getRect(find.byKey(AgentLaunchSheet.agentTileKey('codex')));
      final agRect = tester.getRect(find.byKey(AgentLaunchSheet.agentTileKey('antigravity')));
      expect(dshRect.left, closeTo(claudeRect.left, 0.5));
      expect(claudeRect.left, closeTo(codexRect.left, 0.5));
      expect(codexRect.left, closeTo(agRect.left, 0.5));
      expect(dshRect.width, closeTo(claudeRect.width, 0.5));
      expect(claudeRect.width, closeTo(codexRect.width, 0.5));
      expect(codexRect.width, closeTo(agRect.width, 0.5));
      expect(claudeRect.top, greaterThanOrEqualTo(dshRect.bottom));
      expect(codexRect.top, greaterThanOrEqualTo(claudeRect.bottom));
      expect(agRect.top, greaterThanOrEqualTo(codexRect.bottom));

      // Codex is CLI-only -> displays CLI-only note and inline starting model when Chat segment is selected.
      expect(find.text('仅限 CLI'), findsOneWidget);
      expect(find.text('gpt-5.3-codex'), findsOneWidget);

      // Independent accessible model action button appears only when an agent offers >1 model.
      expect(find.byKey(AgentLaunchSheet.agentModelButtonKey('dsh')), findsOneWidget);
      expect(find.byKey(AgentLaunchSheet.agentModelButtonKey('claude')), findsOneWidget);
      expect(find.byKey(AgentLaunchSheet.agentModelButtonKey('codex')), findsNothing);
      expect(find.byKey(AgentLaunchSheet.agentModelButtonKey('antigravity')), findsNothing);

      final claudeRow = tester.widget<ListPageRow>(find.byKey(AgentLaunchSheet.agentTileKey('claude')));
      expect(claudeRow.trailingSemanticLabel, isNotNull);
      expect(claudeRow.trailingSemanticLabel, contains('Claude Code'));

      // Edit Claude's model via its independent model button -> changes only Claude's row without closing sheet.
      await tester.tap(find.byKey(AgentLaunchSheet.agentModelButtonKey('claude')));
      await pumpFrames(tester, 6);
      await tester.tap(find.byKey(AgentLaunchSheet.modelOptionKey('claude', 'claude-opus-4-1')));
      await pumpFrames(tester, 6);
      expect(find.byKey(AgentLaunchSheet.sheetKey), findsOneWidget);
      expect(
        find.descendant(of: find.byKey(AgentLaunchSheet.agentTileKey('claude')), matching: find.text('claude-opus-4-1')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: find.byKey(AgentLaunchSheet.agentTileKey('codex')), matching: find.text('gpt-5.3-codex')),
        findsOneWidget,
      );

      // Switch surface to CLI and one-tap the Claude row -> closes and opens immediately.
      await tester.tap(find.text('CLI'));
      await pumpFrames(tester, 4);
      await tester.tap(find.byKey(AgentLaunchSheet.agentTileKey('claude')));
      await pumpFrames(tester, 8);

      expect(find.byKey(AgentLaunchSheet.sheetKey), findsNothing);
      final container = ProviderScope.containerOf(tester.element(find.text('open')), listen: false);
      final tab = container.read(agentWorkbenchProvider).activeTab;
      expect(tab, isNotNull);
      expect(tab!.agent, 'claude');
      expect(tab.model, 'claude-opus-4-1');
      expect(tab.surface, 'cli');
      expect(tab.cwd, '/repo/dsh-Go');
    });

    testWidgets('hides Chat/CLI selector when host offers no CLI surface and fabricates no models', (tester) async {
      usePhoneView(tester);
      await tester.pumpWidget(
        testApp(
          Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () => showAgentLaunchSheet(context),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
          overrides: [
            agentConversationBackendProvider.overrideWithValue(_FakeBackend(agents: _chatOnlyAgents)),
          ],
        ),
      );
      await pumpFrames(tester, 4);

      await tester.tap(find.text('open'));
      await pumpFrames(tester, 8);

      expect(find.byKey(AgentLaunchSheet.surfacePickerKey), findsNothing);
      expect(find.byKey(AgentLaunchSheet.agentTileKey('claude')), findsOneWidget);
      expect(find.byKey(AgentLaunchSheet.agentModelButtonKey('claude')), findsNothing);
      expect(find.text('claude-sonnet-4-5'), findsOneWidget);
      expect(find.text('claude-opus-4-1'), findsNothing);
    });

    testWidgets('one-tapping DSH tile closes sheet and sets currentSessionProvider null for native DSH', (
      tester,
    ) async {
      usePhoneView(tester);
      await tester.pumpWidget(
        testApp(
          Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () => showAgentLaunchSheet(context),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
          overrides: [
            agentConversationBackendProvider.overrideWithValue(_FakeBackend(agents: _multiAgents)),
            currentSessionProvider.overrideWith(() => FakeCurrentSession('s1')),
          ],
        ),
      );
      await pumpFrames(tester, 4);
      final container = ProviderScope.containerOf(tester.element(find.text('open')), listen: false);
      expect(container.read(currentSessionProvider), 's1');

      await tester.tap(find.text('open'));
      await pumpFrames(tester, 8);
      await tester.tap(find.byKey(AgentLaunchSheet.agentTileKey('dsh')));
      await pumpFrames(tester, 6);

      expect(find.byKey(AgentLaunchSheet.sheetKey), findsNothing);
      expect(container.read(currentSessionProvider), isNull);
      expect(isExternalAgentTab(container.read(agentWorkbenchProvider).activeTab), isFalse);
    });

    testWidgets(
      'native DSH row resolves host-agent default against catalog before catalog default and retains chosen provider and effort on launch',
      (tester) async {
        usePhoneView(tester);
        const hostAgentsWithDshModel = <AgentConversationAgent>[
          AgentConversationAgent(
            id: 'dsh',
            models: ['deepseek-flash', 'deepseek-reasoner'],
            model: 'deepseek-flash',
            chat: true,
            cli: false,
          ),
          AgentConversationAgent(
            id: 'claude',
            models: ['claude-sonnet-4-5', 'claude-opus-4-1'],
            model: 'claude-sonnet-4-5',
            chat: true,
            cli: true,
          ),
        ];
        const multiProviderCatalog = ModelCatalog(
          defaultSelection: ModelSelection(
            provider: 'deepseek',
            model: 'deepseek-reasoner',
            reasoningEffort: 'high',
          ),
          routableProviders: ['deepseek', 'custom-gw'],
          groups: [
            ProviderGroup('deepseek', 'DeepSeek', [
              ModelInfo(
                provider: 'deepseek',
                id: 'deepseek-reasoner',
                name: 'V4 Pro',
                description: 'Deep reasoning',
                efforts: [
                  ReasoningEffort('low', 'Low', null),
                  ReasoningEffort('high', 'High', null),
                ],
                defaultEffort: 'high',
              ),
              ModelInfo(
                provider: 'deepseek',
                id: 'deepseek-flash',
                name: 'V41 Flash',
                description: 'Fast replies',
                efforts: [
                  ReasoningEffort('off', 'Off', null),
                  ReasoningEffort('low', 'Low', null),
                  ReasoningEffort('high', 'High', null),
                ],
                defaultEffort: 'off',
              ),
            ]),
            ProviderGroup('custom-gw', 'Gateway', [
              ModelInfo(
                provider: 'custom-gw',
                id: 'deepseek-reasoner',
                name: 'GW Reasoner',
                description: 'Gateway reasoner',
                efforts: [
                  ReasoningEffort('low', 'Low', null),
                  ReasoningEffort('high', 'High', null),
                ],
                defaultEffort: 'low',
              ),
            ]),
          ],
          failures: [],
        );

        await tester.pumpWidget(
          testApp(
            Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: FilledButton(
                    onPressed: () => showAgentLaunchSheet(context),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
            overrides: [
              agentConversationBackendProvider.overrideWithValue(_FakeBackend(agents: hostAgentsWithDshModel)),
              modelCatalogProvider.overrideWith((_) async => multiProviderCatalog),
              modelSelectionScopeProvider.overrideWithValue(Object()),
            ],
          ),
        );
        await pumpFrames(tester, 4);

        // 1. Without manual override, DSH row displays host-agent default ('V41 Flash' / deepseek-flash)
        // resolved against catalog rather than catalog.defaultSelection ('V4 Pro'), and launches that exact model.
        await tester.tap(find.text('open'));
        await pumpFrames(tester, 8);
        final dshRowFinder = find.byKey(AgentLaunchSheet.agentTileKey('dsh'));
        expect(find.descendant(of: dshRowFinder, matching: find.text('V41 Flash')), findsOneWidget);
        expect(find.descendant(of: dshRowFinder, matching: find.text('V4 Pro')), findsNothing);

        await tester.tap(dshRowFinder);
        await pumpFrames(tester, 6);
        final container = ProviderScope.containerOf(tester.element(find.text('open')), listen: false);
        final tab1 = container.read(agentWorkbenchProvider).activeTab!;
        expect(tab1.agent, 'dsh');
        expect(tab1.model, 'deepseek-flash');
        final sel1 = container.read(dshDraftModelsProvider)[tab1.key];
        expect(sel1, isNotNull);
        expect(sel1!.provider, 'deepseek');
        expect(sel1.model, 'deepseek-flash');

        // 2. When user picks a model in showModelSheet (custom provider + effort), displayed and launched selection retain both.
        await tester.tap(find.text('open'));
        await pumpFrames(tester, 8);
        await tester.tap(find.byKey(AgentLaunchSheet.agentModelButtonKey('dsh')));
        await pumpFrames(tester, 6);
        await tester.tap(find.text('Gateway'));
        await pumpFrames(tester, 4);
        await tester.tap(find.text('GW Reasoner'));
        await pumpFrames(tester, 4);
        await tester.tap(find.text('高'));
        await tester.pump(const Duration(seconds: 1));
        await pumpFrames(tester, 6);

        expect(
          find.descendant(of: find.byKey(AgentLaunchSheet.agentTileKey('dsh')), matching: find.text('GW Reasoner')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(AgentLaunchSheet.agentTileKey('dsh')));
        await pumpFrames(tester, 6);
        final tab2 = container.read(agentWorkbenchProvider).activeTab!;
        expect(tab2.model, 'deepseek-reasoner');
        final sel2 = container.read(dshDraftModelsProvider)[tab2.key];
        expect(sel2, isNotNull);
        expect(sel2!.provider, 'custom-gw');
        expect(sel2.model, 'deepseek-reasoner');
        expect(sel2.reasoningEffort, 'high');
      },
    );

    for (final locale in const [AppLocale.en, AppLocale.zhCN]) {
      for (final textScale in const [1.0, 1.3]) {
        testWidgets(
          'narrow width (${locale.languageCode}, scale $textScale) renders full agent names and host model IDs on separate lines without clipping',
          (tester) async {
            tester.view.devicePixelRatio = 2;
            tester.view.physicalSize = const Size(720, 1600); // 360x800 narrow phone
            tester.view.padding = const FakeViewPadding(top: 48, bottom: 32);
            tester.view.viewPadding = const FakeViewPadding(top: 48, bottom: 32);
            addTearDown(tester.view.reset);

            const narrowAgents = <AgentConversationAgent>[
              AgentConversationAgent(id: 'dsh', chat: true, cli: false),
              AgentConversationAgent(
                id: 'codex',
                models: ['qa/sn-deepseek-v4.1-flash', 'gpt-5.3-codex'],
                model: 'qa/sn-deepseek-v4.1-flash',
                chat: true,
                cli: true,
              ),
              AgentConversationAgent(
                id: 'antigravity',
                models: ['qa/qorder-deepseek-flash', 'qa/qorder-deepseek-pro'],
                model: 'qa/qorder-deepseek-flash',
                chat: true,
                cli: true,
              ),
              AgentConversationAgent(
                id: 'claude',
                models: ['qa/trae-deepseek-v4.1-flash', 'claude-sonnet-4-5'],
                model: 'qa/trae-deepseek-v4.1-flash',
                chat: true,
                cli: true,
              ),
            ];
            final narrowDshCatalog = ModelCatalog(
              defaultSelection: const ModelSelection(
                provider: 'qa',
                model: 'qa/codearts-deepseek-v4.1-flash',
                reasoningEffort: 'high',
              ),
              routableProviders: const ['qa'],
              groups: const [
                ProviderGroup('qa', 'QA', [
                  ModelInfo(
                    provider: 'qa',
                    id: 'qa/codearts-deepseek-v4.1-flash',
                    name: 'Qa/codearts Deepseek V4.1 Flash',
                    description: 'QA model',
                    efforts: [],
                    defaultEffort: 'high',
                  ),
                ]),
              ],
              failures: const [],
            );

            await tester.pumpWidget(
              ProviderScope(
                overrides: <Override>[
                  accountWalletBalanceProvider.overrideWithValue(null),
                  agentConversationBackendProvider.overrideWithValue(_FakeBackend(agents: narrowAgents)),
                  modelCatalogProvider.overrideWith((_) async => narrowDshCatalog),
                ],
                child: MaterialApp(
                  debugShowCheckedModeBanner: false,
                  theme: testTheme(Brightness.light),
                  locale: locale,
                  supportedLocales: AppLocale.supported,
                  localizationsDelegates: L10n.localizationsDelegates,
                  builder: (context, child) => MediaQuery(
                    data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
                    child: child!,
                  ),
                  home: Builder(
                    builder: (context) => Scaffold(
                      body: Center(
                        child: FilledButton(
                          onPressed: () => showAgentLaunchSheet(context),
                          child: const Text('open'),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
            await pumpFrames(tester, 4);

            await tester.tap(find.text('open'));
            await pumpFrames(tester, 8);
            expect(tester.takeException(), isNull);
            expect(find.byKey(AgentLaunchSheet.sheetKey), findsOneWidget);

            // Single-row ListPageRow roster geometry: all four rows aligned in a single vertical column.
            final dshTileRect = tester.getRect(find.byKey(AgentLaunchSheet.agentTileKey('dsh')));
            final codexTileRect = tester.getRect(find.byKey(AgentLaunchSheet.agentTileKey('codex')));
            final agTileRect = tester.getRect(find.byKey(AgentLaunchSheet.agentTileKey('antigravity')));
            final claudeTileRect = tester.getRect(find.byKey(AgentLaunchSheet.agentTileKey('claude')));
            expect(dshTileRect.left, closeTo(codexTileRect.left, 0.5));
            expect(codexTileRect.left, closeTo(agTileRect.left, 0.5));
            expect(agTileRect.left, closeTo(claudeTileRect.left, 0.5));
            expect(dshTileRect.width, closeTo(codexTileRect.width, 0.5));
            expect(codexTileRect.width, closeTo(agTileRect.width, 0.5));
            expect(agTileRect.width, closeTo(claudeTileRect.width, 0.5));
            expect(codexTileRect.top, greaterThanOrEqualTo(dshTileRect.bottom));
            expect(agTileRect.top, greaterThanOrEqualTo(codexTileRect.bottom));
            expect(claudeTileRect.top, greaterThanOrEqualTo(agTileRect.bottom));

            final expectedRows = <(String, String, String)>[
              ('dsh', 'DSH', 'Qa/codearts Deepseek V4.1 Flash'),
              ('codex', 'Codex', 'qa/sn-deepseek-v4.1-flash'),
              ('antigravity', 'Antigravity', 'qa/qorder-deepseek-flash'),
              ('claude', 'Claude Code', 'qa/trae-deepseek-v4.1-flash'),
            ];

            for (final (agentId, agentName, modelId) in expectedRows) {
              final rowFinder = find.byKey(AgentLaunchSheet.agentTileKey(agentId));
              await tester.ensureVisible(rowFinder);
              await pumpFrames(tester, 2);

              final rowWidget = tester.widget<ListPageRow>(rowFinder);
              expect(rowWidget.titleMaxLines, greaterThanOrEqualTo(2));
              expect(rowWidget.subtitleMaxLines, greaterThanOrEqualTo(2));

              final agentTextFinder = find.descendant(of: rowFinder, matching: find.text(agentName));
              final modelTextFinder = find.descendant(of: rowFinder, matching: find.text(modelId));
              expect(agentTextFinder, findsOneWidget);
              expect(modelTextFinder, findsOneWidget);

              final agentParagraph = tester.renderObject<RenderParagraph>(agentTextFinder);
              final modelParagraph = tester.renderObject<RenderParagraph>(modelTextFinder);
              expect(agentParagraph.didExceedMaxLines, isFalse);
              expect(modelParagraph.didExceedMaxLines, isFalse);

              final rowRect = tester.getRect(rowFinder);
              final agentRect = tester.getRect(agentTextFinder);
              final modelRect = tester.getRect(modelTextFinder);
              expect(agentRect.left, greaterThanOrEqualTo(rowRect.left));
              expect(agentRect.right, lessThanOrEqualTo(rowRect.right));
              expect(modelRect.left, greaterThanOrEqualTo(rowRect.left));
              expect(modelRect.right, lessThanOrEqualTo(rowRect.right));
              expect(modelRect.bottom, lessThanOrEqualTo(rowRect.bottom));
              expect(modelRect.top, greaterThanOrEqualTo(agentRect.bottom - 0.5));
            }

            // Tapping Claude's independent model action button opens the model sheet, wraps long qa/... alias
            // options without clipping, and selecting a model changes ONLY Claude's row.
            final claudeRow = find.byKey(AgentLaunchSheet.agentTileKey('claude'));
            final claudeModelBtn = find.byKey(AgentLaunchSheet.agentModelButtonKey('claude'));
            await tester.ensureVisible(claudeModelBtn);
            await pumpFrames(tester, 2);
            await tester.tap(claudeModelBtn);
            await pumpFrames(tester, 6);

            final longOptionFinder = find.byKey(
              AgentLaunchSheet.modelOptionKey('claude', 'qa/trae-deepseek-v4.1-flash'),
            );
            expect(longOptionFinder, findsOneWidget);
            final longOptionRow = tester.widget<ListPageRow>(longOptionFinder);
            expect(longOptionRow.titleMaxLines, greaterThanOrEqualTo(2));
            final longOptionTextFinder = find.descendant(
              of: longOptionFinder,
              matching: find.text('qa/trae-deepseek-v4.1-flash'),
            );
            expect(tester.renderObject<RenderParagraph>(longOptionTextFinder).didExceedMaxLines, isFalse);

            await tester.tap(find.byKey(AgentLaunchSheet.modelOptionKey('claude', 'claude-sonnet-4-5')));
            await pumpFrames(tester, 6);
            expect(
              find.descendant(of: claudeRow, matching: find.text('claude-sonnet-4-5')),
              findsOneWidget,
            );
            // Other rows remain untouched.
            expect(
              find.descendant(
                of: find.byKey(AgentLaunchSheet.agentTileKey('dsh')),
                matching: find.text('Qa/codearts Deepseek V4.1 Flash'),
              ),
              findsOneWidget,
            );
            expect(
              find.descendant(
                of: find.byKey(AgentLaunchSheet.agentTileKey('codex')),
                matching: find.text('qa/sn-deepseek-v4.1-flash'),
              ),
              findsOneWidget,
            );
            expect(
              find.descendant(
                of: find.byKey(AgentLaunchSheet.agentTileKey('antigravity')),
                matching: find.text('qa/qorder-deepseek-flash'),
              ),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);
          },
        );
      }
    }

    testWidgets(
      '360dp dark mode at 1.3x CLI surface renders single-row ListPageRow roster and surface note without clipping',
      (tester) async {
        tester.view.devicePixelRatio = 2;
        tester.view.physicalSize = const Size(720, 1600); // 360x800 narrow phone
        tester.view.padding = const FakeViewPadding(top: 48, bottom: 32);
        tester.view.viewPadding = const FakeViewPadding(top: 48, bottom: 32);
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          ProviderScope(
            overrides: <Override>[
              accountWalletBalanceProvider.overrideWithValue(null),
              agentConversationBackendProvider.overrideWithValue(_FakeBackend(agents: _multiAgents)),
              agentUiPreferencesProvider.overrideWithBuild(
                (ref, _) => const AgentUiPreferences(defaultAgentId: 'codex'),
              ),
            ],
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: testTheme(Brightness.dark),
              locale: AppLocale.en,
              supportedLocales: AppLocale.supported,
              localizationsDelegates: L10n.localizationsDelegates,
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.3)),
                child: child!,
              ),
              home: Builder(
                builder: (context) => Scaffold(
                  body: Center(
                    child: FilledButton(
                      onPressed: () => showAgentLaunchSheet(context),
                      child: const Text('open'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await pumpFrames(tester, 4);

        await tester.tap(find.text('open'));
        await pumpFrames(tester, 8);
        await tester.tap(find.text('CLI'));
        await pumpFrames(tester, 4);

        final dshTile = find.byKey(AgentLaunchSheet.agentTileKey('dsh'));
        final claudeTile = find.byKey(AgentLaunchSheet.agentTileKey('claude'));
        final codexTile = find.byKey(AgentLaunchSheet.agentTileKey('codex'));
        final dshRect = tester.getRect(dshTile);
        final claudeRect = tester.getRect(claudeTile);
        final codexRect = tester.getRect(codexTile);
        expect(dshRect.left, closeTo(claudeRect.left, 0.5));
        expect(claudeRect.left, closeTo(codexRect.left, 0.5));
        expect(claudeRect.width, closeTo(dshRect.width, 0.5));
        expect(claudeRect.top, greaterThanOrEqualTo(dshRect.bottom));
        expect(codexRect.top, greaterThanOrEqualTo(claudeRect.bottom));
        expect(find.descendant(of: dshTile, matching: find.text('Chat only')), findsOneWidget);
        expect(find.descendant(of: codexTile, matching: find.text('Default')), findsOneWidget);

        final claudeLabel = find.descendant(of: claudeTile, matching: find.text('Claude Code'));
        expect(claudeLabel, findsOneWidget);
        final claudeParagraph = tester.renderObject<RenderParagraph>(claudeLabel);
        expect(claudeParagraph.didExceedMaxLines, isFalse);
        final labelRect = tester.getRect(claudeLabel);
        expect(labelRect.left, greaterThanOrEqualTo(claudeRect.left));
        expect(labelRect.right, lessThanOrEqualTo(claudeRect.right));
        expect(labelRect.bottom, lessThanOrEqualTo(claudeRect.bottom));
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('entry points and legacy fallback', () {
    testWidgets('SessionsDrawer NewChatButton opens AgentLaunchSheet on legacy host and fallback selects native new chat', (
      tester,
    ) async {
      usePhoneView(tester);
      var closed = 0;
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: SessionsDrawer(onClose: () => closed++, onOpen: (_) {}),
          ),
          overrides: [
            agentConversationBackendProvider.overrideWithValue(_FakeBackend(agents: null)),
            localRuntimeProvider.overrideWith(
              () => FakeRuntime(const LocalRuntimeState(loaded: true, status: runningStatus)),
            ),
            settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true))),
            sessionsProvider.overrideWith(() => FakeSessions(sampleSessions())),
            currentSessionProvider.overrideWith(() => FakeCurrentSession('s2')),
          ],
        ),
      );
      await pumpFrames(tester, 6);

      await tester.tap(find.byType(NewChatButton));
      await pumpFrames(tester, 8);

      expect(closed, 1);
      expect(find.byKey(AgentLaunchSheet.sheetKey), findsOneWidget);
      expect(find.byKey(AgentLaunchSheet.fallbackNativeButtonKey), findsOneWidget);
      final container = ProviderScope.containerOf(tester.element(find.byType(SessionsDrawer)), listen: false);
      expect(container.read(currentSessionProvider), 's2');

      await tester.tap(find.byKey(AgentLaunchSheet.fallbackNativeButtonKey));
      await pumpFrames(tester, 6);

      expect(find.byKey(AgentLaunchSheet.sheetKey), findsNothing);
      expect(container.read(currentSessionProvider), isNull);
    });

    testWidgets('SessionsDrawer NewChatButton opens AgentLaunchSheet on multi-agent host', (tester) async {
      usePhoneView(tester);
      var closed = 0;
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: SessionsDrawer(onClose: () => closed++, onOpen: (_) {}),
          ),
          overrides: [
            agentConversationBackendProvider.overrideWithValue(_FakeBackend(agents: _multiAgents)),
            localRuntimeProvider.overrideWith(
              () => FakeRuntime(const LocalRuntimeState(loaded: true, status: runningStatus)),
            ),
            settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true))),
            sessionsProvider.overrideWith(() => FakeSessions(sampleSessions())),
            currentSessionProvider.overrideWith(() => FakeCurrentSession('s2')),
          ],
        ),
      );
      await pumpFrames(tester, 6);

      await tester.tap(find.byType(NewChatButton));
      await pumpFrames(tester, 8);

      expect(closed, 1);
      expect(find.byKey(AgentLaunchSheet.sheetKey), findsOneWidget);
    });

    testWidgets(
      'openNewConversationEntry presents sheet immediately for loading, error, and DSH-only catalog states',
      (tester) async {
        usePhoneView(tester);
        var catalogCompleter = Completer<List<AgentConversationAgent>?>();
        var catalogCalls = 0;

        await tester.pumpWidget(
          testApp(
            Builder(
              builder: (context) => Consumer(
                builder: (context, ref, _) => Scaffold(
                  body: Center(
                    child: FilledButton(
                      onPressed: () => openNewConversationEntry(context, ref),
                      child: const Text('launch'),
                    ),
                  ),
                ),
              ),
            ),
            overrides: [
              agentConversationCatalogProvider.overrideWith((_) {
                catalogCalls++;
                return catalogCompleter.future;
              }),
              modelCatalogProvider.overrideWith((_) async => testCatalog),
              currentSessionProvider.overrideWith(() => FakeCurrentSession('s1')),
            ],
          ),
        );
        await pumpFrames(tester, 4);

        // 1. Loading: sheet opens immediately without waiting for catalog future.
        await tester.tap(find.text('launch'));
        await pumpFrames(tester, 6);
        expect(find.byKey(AgentLaunchSheet.sheetKey), findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        expect(find.byKey(AgentLaunchSheet.fallbackNativeButtonKey), findsOneWidget);

        // 2. Error: failing the catalog shows error state + retry + native fallback inside the open sheet.
        catalogCompleter.completeError(StateError('catalog offline'));
        await pumpFrames(tester, 6);
        expect(find.byKey(AgentLaunchSheet.sheetKey), findsOneWidget);
        expect(find.byKey(AgentLaunchSheet.fallbackNativeButtonKey), findsOneWidget);
        expect(find.text('重试'), findsOneWidget);

        // 3. DSH-only: retrying and resolving to a DSH-only catalog renders DSH row with inline model and model button.
        catalogCompleter = Completer<List<AgentConversationAgent>?>()
          ..complete(const [AgentConversationAgent(id: 'dsh', chat: true, cli: false)]);
        await tester.tap(find.text('重试'));
        await pumpFrames(tester, 6);
        expect(catalogCalls, 2);
        expect(find.byKey(AgentLaunchSheet.agentTileKey('dsh')), findsOneWidget);
        expect(find.byKey(AgentLaunchSheet.agentModelButtonKey('dsh')), findsOneWidget);

        await tester.tap(find.byKey(AgentLaunchSheet.agentTileKey('dsh')));
        await pumpFrames(tester, 6);
        expect(find.byKey(AgentLaunchSheet.sheetKey), findsNothing);
        final container = ProviderScope.containerOf(tester.element(find.text('launch')), listen: false);
        expect(container.read(currentSessionProvider), isNull);
        expect(container.read(agentWorkbenchProvider).activeTab?.agent, 'dsh');
      },
    );

    testWidgets(
      'explicit workspace is shown and selected only on launch/fallback, and invalidated on host switch',
      (tester) async {
        usePhoneView(tester);
        const ws1 = Workspace(workspaceId: 'w1', title: 'Workspace One', path: '/repo/one', sessionIds: []);
        await tester.pumpWidget(
          testApp(
            Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: FilledButton(
                    onPressed: () => showAgentLaunchSheet(context, workspace: ws1),
                    child: const Text('open-ws'),
                  ),
                ),
              ),
            ),
            overrides: [
              agentConversationBackendProvider.overrideWithValue(_FakeBackend(agents: _multiAgents)),
              workspacesProvider.overrideWith(
                () => _FakeWorkspaces(const WorkspacesState(status: WorkspacesStatus.ready, workspaces: [ws1])),
              ),
              workspacePrefsProvider.overrideWith(
                () => _FakeWorkspacePrefs(const WorkspacePrefs(loaded: true)),
              ),
            ],
          ),
        );
        await pumpFrames(tester, 4);
        final container = ProviderScope.containerOf(tester.element(find.text('open-ws')), listen: false);

        // Opening with explicit workspace displays its title without selecting it yet.
        await tester.tap(find.text('open-ws'));
        await pumpFrames(tester, 8);
        expect(find.byKey(AgentLaunchSheet.workspaceSubtitleKey), findsOneWidget);
        expect(find.text('Workspace One'), findsOneWidget);
        expect(container.read(workspacePrefsProvider).selected, isNull);

        // Switching hosts while open invalidates the old host's explicit workspace.
        container.read(activeHostProvider.notifier).select(HostRef.ssh('other-host'));
        await pumpFrames(tester, 6);
        expect(find.text('Workspace One'), findsNothing);
        await tester.tap(find.byKey(AgentLaunchSheet.agentTileKey('claude')));
        await pumpFrames(tester, 6);
        expect(container.read(workspacePrefsProvider).selected, isNull);
        expect(container.read(agentWorkbenchProvider).activeTab?.cwd, isNull);
      },
    );

    testWidgets('DSH native new screen shows first-entry picker + header + with usual DSH presets on multi-agent host', (
      tester,
    ) async {
      usePhoneView(tester);
      mockClipboard(tester);
      final conn = _newChatHostConnection();
      final harness = ChatHarness(newChatCatalogs: true);
      await tester.pumpWidget(
        testApp(
          const ChatScreen(),
          overrides: [
            activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(conn)),
            agentConversationBackendProvider.overrideWithValue(_FakeBackend(agents: _multiAgents)),
            ...harness.overrides.skip(1),
          ],
        ),
      );
      await pumpFrames(tester, 8);

      // Usual DSH presets & permissions remain on the native new screen.
      expect(find.byType(NewChatOptions), findsOneWidget);
      expect(find.byKey(const ValueKey('new-chat-preset')), findsOneWidget);
      expect(find.byKey(const ValueKey('new-chat-permission')), findsOneWidget);

      // First-entry picker and header + are shown on multi-agent host.
      expect(find.byKey(HomeAgentFirstEntryPicker.pickerKey), findsOneWidget);
      expect(find.byKey(const ValueKey('chat-new-chat')), findsOneWidget);

      // Tapping header + opens the full launch sheet.
      await tester.tap(find.byKey(const ValueKey('chat-new-chat')));
      await pumpFrames(tester, 8);
      expect(find.byKey(AgentLaunchSheet.sheetKey), findsOneWidget);
      Navigator.of(tester.element(find.byKey(AgentLaunchSheet.sheetKey))).pop();
      await pumpFrames(tester, 6);

      // One-tapping Codex on the home first-entry picker opens a Codex CLI draft immediately.
      await tester.tap(find.byKey(HomeAgentFirstEntryPicker.agentChipKey('codex')));
      await pumpFrames(tester, 6);
      final container = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)), listen: false);
      final tab = container.read(agentWorkbenchProvider).activeTab;
      expect(tab, isNotNull);
      expect(tab!.agent, 'codex');
      expect(tab.surface, 'cli');
      expect(tab.model, 'gpt-5.3-codex');
    });

    testWidgets('legacy host hides first-entry picker, keeps header + available on blank chat, and keeps usual DSH presets', (
      tester,
    ) async {
      usePhoneView(tester);
      mockClipboard(tester);
      final conn = _newChatHostConnection();
      final harness = ChatHarness(newChatCatalogs: true);
      await tester.pumpWidget(
        testApp(
          const ChatScreen(),
          overrides: [
            activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(conn)),
            agentConversationBackendProvider.overrideWithValue(_FakeBackend(agents: null)),
            ...harness.overrides.skip(1),
          ],
        ),
      );
      await pumpFrames(tester, 8);

      expect(find.byKey(HomeAgentFirstEntryPicker.pickerKey), findsNothing);
      expect(find.byKey(const ValueKey('chat-new-chat')), findsOneWidget);
      expect(find.byType(NewChatOptions), findsOneWidget);
    });

    testWidgets('child subagent session keeps header without + even on multi-agent host', (tester) async {
      usePhoneView(tester);
      mockClipboard(tester);
      final childHarness = ChatHarness(session: 'child-1');
      await tester.pumpWidget(
        testApp(
          const ChatScreen(),
          overrides: [
            agentConversationBackendProvider.overrideWithValue(_FakeBackend(agents: _multiAgents)),
            subagentParentProvider('child-1').overrideWithValue(
              const SubagentParent(
                address: SubagentAddress(
                  parentSessionId: 'lead-1',
                  childSessionId: 'child-1',
                  mode: SubagentMode.continuable,
                ),
                parentTitle: '主对话',
                label: '子任务',
              ),
            ),
            ...childHarness.overrides,
          ],
        ),
      );
      await pumpFrames(tester, 8);

      expect(find.byKey(const ValueKey('chat-new-chat')), findsNothing);
    });

    testWidgets('SystemEntryHost opens launch sheet immediately on bare new-chat shortcut without selecting native and returns to native on compose/open', (
      tester,
    ) async {
      usePhoneView(tester);
      final bridge = _FakeLauncherBridge();
      addTearDown(bridge.close);
      var revealed = 0;

      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: SystemEntryHost(onReveal: (_) => revealed++),
          ),
          overrides: [
            launcherBridgeProvider.overrideWithValue(bridge),
            agentConversationBackendProvider.overrideWithValue(_FakeBackend(agents: _multiAgents)),
          ],
        ),
      );
      await pumpFrames(tester, 4);
      final container = ProviderScope.containerOf(tester.element(find.byType(SystemEntryHost)), listen: false);
      container.read(agentWorkbenchProvider.notifier).newDraft(_multiAgents[1]);
      expect(isExternalAgentTab(container.read(agentWorkbenchProvider).activeTab), isTrue);

      // Bare NewChatEntry reveals chat and opens AgentLaunchSheet immediately without clearing active external tab.
      bridge.emit(const NewChatEntry());
      await pumpFrames(tester, 8);
      expect(revealed, greaterThanOrEqualTo(1));
      expect(isExternalAgentTab(container.read(agentWorkbenchProvider).activeTab), isTrue);
      expect(find.byKey(AgentLaunchSheet.sheetKey), findsOneWidget);

      // Dismiss sheet, then emit text compose -> returns to native without sheet.
      Navigator.of(tester.element(find.byKey(AgentLaunchSheet.sheetKey))).pop();
      await pumpFrames(tester, 6);
      bridge.emit(const NewChatEntry(text: 'from shortcut'));
      await pumpFrames(tester, 6);

      expect(find.byKey(AgentLaunchSheet.sheetKey), findsNothing);
      expect(isExternalAgentTab(container.read(agentWorkbenchProvider).activeTab), isFalse);
      expect(container.read(composeInboxProvider).single.text, 'from shortcut');

      // OpenChatEntry returns from external tab to native session.
      container.read(agentWorkbenchProvider.notifier).newDraft(_multiAgents[1]);
      bridge.emit(const OpenChatEntry(HostRef.local, 'native-42'));
      await pumpFrames(tester, 6);
      expect(isExternalAgentTab(container.read(agentWorkbenchProvider).activeTab), isFalse);
      expect(container.read(currentSessionProvider), 'native-42');
    });
  });

  group('HomeShell and standalone ChatScreen workbench mount', () {
    testWidgets(
      'HomeShell mounts no top workbench strip, recovers full status-bar safe area on native and external surfaces, and switches via sidebar',
      (tester) async {
        usePhoneView(tester);
        mockClipboard(tester);
        final harness = ChatHarness()..sessions.listed = sampleSessions();
        await tester.pumpWidget(
          testApp(
            const HomeShell(),
            overrides: [
              agentConversationBackendProvider.overrideWithValue(_FakeBackend(agents: _multiAgents)),
              workspacesProvider.overrideWith(
                () => _FakeWorkspaces(const WorkspacesState(status: WorkspacesStatus.ready, workspaces: [])),
              ),
              ...harness.overrides,
            ],
          ),
        );
        await pumpFrames(tester, 6);

        const topInset = 24.0; // usePhoneView sets top padding = 48 physical / 2.0 dpr = 24 logical dp
        const removedTabBarKey = ValueKey<String>('agent-conversation-tab-bar');

        expect(find.byKey(removedTabBarKey), findsNothing);
        expect(find.byType(AgentConversationView), findsNothing);
        expect(find.byKey(const ValueKey('chat-header-bar')), findsOneWidget);
        expect(find.byKey(const ValueKey('chat-new-chat')), findsOneWidget);
        expect(tester.getTopLeft(find.byKey(const ValueKey('chat-header-bar'))).dy, topInset);

        final container = ProviderScope.containerOf(tester.element(find.byType(HomeShell)), listen: false);
        final claudeKey = container.read(agentWorkbenchProvider.notifier).newDraft(_multiAgents[1]);
        await pumpFrames(tester, 6);

        expect(find.byKey(removedTabBarKey), findsNothing);
        expect(find.byType(AgentConversationView), findsOneWidget);
        expect(find.byKey(const ValueKey('chat-header-bar')), findsNothing);
        // External header sits directly at status-bar safe area topInset with no extra strip above it.
        expect(tester.getTopLeft(find.byKey(AgentConversationView.headerKey('claude'))).dy, topInset);
        expect(find.byKey(AgentConversationView.drawerButtonKey), findsOneWidget);

        // Open sidebar drawer from external conversation's menu button and switch back to native DSH session s1.
        await tester.tap(find.byKey(AgentConversationView.drawerButtonKey));
        await pumpFrames(tester, 8);
        await tester.tap(find.byKey(const ValueKey('session-s1')));
        await pumpFrames(tester, 8);

        expect(find.byKey(removedTabBarKey), findsNothing);
        expect(find.byType(AgentConversationView), findsNothing);
        expect(container.read(currentSessionProvider), 's1');
        expect(find.byKey(const ValueKey('chat-header-bar')), findsOneWidget);
        expect(tester.getTopLeft(find.byKey(const ValueKey('chat-header-bar'))).dy, topInset);

        // Open sidebar drawer from native ChatHeader menu button and switch back to the preserved Claude draft tab.
        await tester.tap(find.byKey(const ValueKey('chat-menu')));
        await pumpFrames(tester, 8);
        await tester.tap(find.byKey(MixedConversationList.externalTileKey('tab:$claudeKey')));
        await pumpFrames(tester, 8);

        expect(find.byKey(removedTabBarKey), findsNothing);
        expect(find.byType(AgentConversationView), findsOneWidget);
        expect(container.read(agentWorkbenchProvider).activeKey, claudeKey);
        expect(tester.getTopLeft(find.byKey(AgentConversationView.headerKey('claude'))).dy, topInset);
      },
    );

    testWidgets(
      'standalone ChatScreen respects active external tab with no top strip, no duplicate header, and intact top inset',
      (tester) async {
        usePhoneView(tester);
        mockClipboard(tester);
        final harness = ChatHarness();
        var drawerOpened = 0;
        await tester.pumpWidget(
          testApp(
            ChatScreen(onOpenDrawer: () => drawerOpened++),
            overrides: [
              agentConversationBackendProvider.overrideWithValue(_FakeBackend(agents: _multiAgents)),
              workspacesProvider.overrideWith(
                () => _FakeWorkspaces(const WorkspacesState(status: WorkspacesStatus.ready, workspaces: [])),
              ),
              ...harness.overrides,
            ],
          ),
        );
        await pumpFrames(tester, 6);

        const topInset = 24.0;
        const removedTabBarKey = ValueKey<String>('agent-conversation-tab-bar');

        expect(find.byType(AgentConversationView), findsNothing);
        expect(find.byKey(removedTabBarKey), findsNothing);
        expect(find.byKey(const ValueKey('chat-header-bar')), findsOneWidget);
        expect(tester.getTopLeft(find.byKey(const ValueKey('chat-header-bar'))).dy, topInset);

        final container = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)), listen: false);
        container.read(agentWorkbenchProvider.notifier).newDraft(_multiAgents[1]);
        await pumpFrames(tester, 6);

        expect(find.byKey(removedTabBarKey), findsNothing);
        expect(find.byType(AgentConversationView), findsOneWidget);
        expect(find.byKey(const ValueKey('chat-header-bar')), findsNothing);
        expect(tester.getTopLeft(find.byKey(AgentConversationView.headerKey('claude'))).dy, topInset);
        await tester.tap(find.byKey(AgentConversationView.drawerButtonKey));
        await pumpFrames(tester, 2);
        expect(drawerOpened, 1);

        // Switching back to native DSH restores native screen at the top safe area with no top strip.
        container.read(agentWorkbenchProvider.notifier).showNative(null);
        await pumpFrames(tester, 6);
        expect(find.byType(AgentConversationView), findsNothing);
        expect(find.byKey(removedTabBarKey), findsNothing);
        expect(find.byKey(const ValueKey('chat-header-bar')), findsOneWidget);
        expect(tester.getTopLeft(find.byKey(const ValueKey('chat-header-bar'))).dy, topInset);
      },
    );

    testWidgets('independent DSH draft tabs isolate text and model across external tabs and bind only the sending tab', (
      tester,
    ) async {
      usePhoneView(tester);
      mockClipboard(tester);
      final conn = _newChatHostConnection();
      final harness = ChatHarness(created: 'fresh-dsh-1', newChatCatalogs: true);
      await tester.pumpWidget(
        testApp(
          const ChatScreen(),
          overrides: [
            activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(conn)),
            agentConversationBackendProvider.overrideWithValue(_FakeBackend(agents: _multiAgents)),
            ...harness.overrides.skip(1),
          ],
        ),
      );
      await pumpFrames(tester, 8);

      final container = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)), listen: false);
      final wb = container.read(agentWorkbenchProvider.notifier);

      // Open first DSH draft tab, type text, and select V41 Flash model.
      final draft1Key = wb.newDraft(_multiAgents.first);
      await pumpFrames(tester, 6);
      await tester.enterText(find.byType(TextField), 'draft one text');
      await pumpFrames(tester, 2);
      await tester.tap(find.byType(ModelChip));
      await pumpFrames(tester, 6);
      await tester.tap(find.text('V41 Flash'));
      await pumpFrames(tester, 4);
      await tester.tapAt(const Offset(20, 120));
      await pumpFrames(tester, 4);
      expect(find.descendant(of: find.byType(ModelChip), matching: find.textContaining('V41 Flash')), findsOneWidget);

      // Switch to external Claude tab, then open a second DSH draft tab.
      wb.newDraft(_multiAgents[1]);
      await pumpFrames(tester, 6);
      expect(find.byType(AgentConversationView), findsOneWidget);

      final draft2Key = wb.newDraft(_multiAgents.first);
      await pumpFrames(tester, 6);
      expect(find.byType(AgentConversationView), findsNothing);

      // Second DSH draft starts clean: neither text nor V41 Flash leaks from draft 1.
      final draft2Field = tester.widget<TextField>(find.byType(TextField));
      expect(draft2Field.controller?.text, isEmpty);
      expect(find.descendant(of: find.byType(ModelChip), matching: find.textContaining('V4 Pro')), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'draft two text');
      await pumpFrames(tester, 2);

      // Return to draft 1: its text and V41 Flash selection are preserved intact.
      wb.activate(draft1Key);
      await pumpFrames(tester, 6);
      final draft1Field = tester.widget<TextField>(find.byType(TextField));
      expect(draft1Field.controller?.text, 'draft one text');
      expect(find.descendant(of: find.byType(ModelChip), matching: find.textContaining('V41 Flash')), findsOneWidget);

      // Sending from draft 1 creates fresh-dsh-1, applies V41 Flash, and binds ONLY draft 1.
      await tester.tap(find.byIcon(AppIcons.send));
      await pumpFrames(tester, 8);

      expect(harness.controllers['fresh-dsh-1']!.sent, ['draft one text']);
      expect(harness.controllers['fresh-dsh-1']!.models.single.model, 'deepseek-flash');
      final tabs = container.read(agentWorkbenchProvider).tabs;
      final tab1 = tabs.firstWhere((t) => t.key == draft1Key);
      final tab2 = tabs.firstWhere((t) => t.key == draft2Key);
      expect(tab1.dshSessionId, 'fresh-dsh-1');
      expect(tab2.dshSessionId, isNull);

      // Switching to draft 2 still shows its untouched draft text and default model.
      wb.activate(draft2Key);
      await pumpFrames(tester, 6);
      expect(tester.widget<TextField>(find.byType(TextField)).controller?.text, 'draft two text');
      expect(find.descendant(of: find.byType(ModelChip), matching: find.textContaining('V4 Pro')), findsOneWidget);
    });
  });
}
