// End-to-end widget tests for Settings › Agents, AgentLaunchSheet fixed header
// action, explicit workspace propagation through picker -> Settings / setup ->
// launch, offline/loading neutral CLI discovery vs DSH-only/legacy detection,
// named agent CRUD/edit/launch with visible name, and host/identity isolation.

import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/agent_launch_profiles.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/features_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/models_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/state/star_prompt.dart' show starLinkOpenerProvider;
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/agents/agent_cli_setup_sheet.dart';
import 'package:dsh_app/ui/agents/agent_conversation_tab_bar.dart';
import 'package:dsh_app/ui/agents/agent_conversation_view.dart';
import 'package:dsh_app/ui/agents/agent_launch_sheet.dart';
import 'package:dsh_app/ui/agents/agent_profile_form_page.dart';
import 'package:dsh_app/ui/agents/agents_settings_page.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/common/list_page_row.dart';
import 'package:dsh_app/ui/common/sheet_title_bar.dart';
import 'package:dsh_app/ui/settings/search/settings_search_page.dart';
import 'package:dsh_app/ui/settings/settings_screen.dart';
import 'package:dsh_app/ui/settings/settings_widgets.dart' show SettingsSection, SettingsTile;
import 'package:dsh_app/ui/shell/drawer/mixed_conversation_list.dart';
import 'package:dsh_client/dsh_client.dart' hide SettingsSection;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

import '../chat/support/harness.dart' show loadTestFonts, pumpFrames, testApp, testTheme, usePhoneView;
import '../phone/support.dart' show FixedActiveHost, FixedHosts;
import '../shell/golden_harness.dart' show FakeCurrentSession, FakeRuntime, FakeSessions, FakeSettings, runningStatus;

const _hostA = HostRef.local;
const _hostB = HostRef.ssh('remote-b');
const _dshOnly = AgentConversationAgent(id: 'dsh', chat: true, cli: false);
const _codexDetected = AgentConversationAgent(
  id: 'codex',
  models: ['supported'],
  model: 'supported',
  chat: false,
  cli: true,
);
const _multiProviderCatalog = ModelCatalog(
  defaultSelection: ModelSelection(provider: 'first', model: 'same-id', reasoningEffort: 'low'),
  routableProviders: ['first', 'second'],
  failures: [],
  groups: [
    ProviderGroup('first', 'First', [
      ModelInfo(
        provider: 'first',
        id: 'same-id',
        name: 'Shared Model',
        efforts: [ReasoningEffort('low', 'Low', null)],
      ),
    ]),
    ProviderGroup('second', 'Second', [
      ModelInfo(
        provider: 'second',
        id: 'same-id',
        name: 'Shared Model',
        efforts: [
          ReasoningEffort('low', 'Low', null),
          ReasoningEffort('high', 'High', null),
        ],
      ),
    ]),
  ],
);

const _samplePresets = <AgentPresetInfo>[
  AgentPresetInfo(id: 'standard', isDefault: true),
  AgentPresetInfo(id: 'minimal'),
];

class _HostCtrl extends ActiveHostController {
  @override
  HostRef build() => _hostA;

  @override
  void select(HostRef value) => state = value;
}

enum _CatalogMode { dshOnly, withCodex, legacyNull, offlineError, loading }

class _CatalogModeCtrl extends Notifier<_CatalogMode> {
  @override
  _CatalogMode build() => _CatalogMode.dshOnly;

  void set(_CatalogMode mode) => state = mode;
}

final _catalogModeProvider = NotifierProvider<_CatalogModeCtrl, _CatalogMode>(_CatalogModeCtrl.new);

class _IdentityGenCtrl extends Notifier<int> {
  @override
  int build() => 0;

  void set(int value) => state = value;
}

final _identityGenProvider = NotifierProvider<_IdentityGenCtrl, int>(_IdentityGenCtrl.new);

class _FakeWorkspaces extends WorkspacesController {
  _FakeWorkspaces(this.initial);
  final WorkspacesState initial;

  @override
  WorkspacesState build() => initial;
}

class _RecordingWorkspacePrefs extends WorkspacePrefsController {
  final List<String?> selectedIds = [];

  @override
  WorkspacePrefs build() => const WorkspacePrefs(loaded: true);

  @override
  Future<void> select(String? workspaceId) async {
    selectedIds.add(workspaceId);
    state = state.copyWith(selected: () => workspaceId);
  }
}

Future<void> _tapVisible(WidgetTester tester, Finder target) async {
  expect(target, findsAtLeastNWidgets(1));
  final item = target.first;
  if (item.hitTestable().evaluate().isEmpty) {
    await Scrollable.ensureVisible(tester.element(item), alignment: 0.5);
    await pumpFrames(tester, 4);
  }
  await tester.tap(item);
  await pumpFrames(tester, 8);
}

List<Override> _baseOverrides({
  _CatalogMode initialCatalog = _CatalogMode.dshOnly,
  Completer<List<AgentConversationAgent>?>? pendingCatalog,
  _RecordingWorkspacePrefs? workspacePrefs,
  List<Workspace> workspaces = const [],
  List<AgentConversationAgent> Function()? managedCatalog,
}) => [
  activeHostProvider.overrideWith(_HostCtrl.new),
  activeConnectionProvider.overrideWithValue(const AsyncData(null)),
  readListIdentityProvider.overrideWith(
    (ref) => ReadListIdentity('${ref.watch(activeHostProvider).id}:${ref.watch(_identityGenProvider)}'),
  ),
  verifiedHostPreferenceIdentityProvider.overrideWith(
    (ref) => ReadListIdentity('${ref.watch(activeHostProvider).id}:${ref.watch(_identityGenProvider)}'),
  ),
  _catalogModeProvider.overrideWith(() => _InitialCatalogModeCtrl(initialCatalog)),
  agentConversationCatalogProvider.overrideWith((ref) async {
    if (managedCatalog != null) return managedCatalog();
    final mode = ref.watch(_catalogModeProvider);
    switch (mode) {
      case _CatalogMode.dshOnly:
        return const [_dshOnly];
      case _CatalogMode.withCodex:
        return const [_dshOnly, _codexDetected];
      case _CatalogMode.legacyNull:
        return null;
      case _CatalogMode.offlineError:
        throw StateError('host offline');
      case _CatalogMode.loading:
        return await (pendingCatalog ?? Completer<List<AgentConversationAgent>?>()).future;
    }
  }),
  currentModelCatalogProvider.overrideWithValue(_multiProviderCatalog),
  modelCatalogProvider.overrideWith((_) async => _multiProviderCatalog),
  agentPresetsProvider.overrideWith((_) async => _samplePresets),
  if (workspaces.isNotEmpty)
    workspacesProvider.overrideWith(
      () => _FakeWorkspaces(WorkspacesState(status: WorkspacesStatus.ready, workspaces: workspaces)),
    ),
  if (workspacePrefs != null) workspacePrefsProvider.overrideWith(() => workspacePrefs),
];

class _InitialCatalogModeCtrl extends _CatalogModeCtrl {
  _InitialCatalogModeCtrl(this._initial);
  final _CatalogMode _initial;

  @override
  _CatalogMode build() => _initial;
}

void main() {
  setUpAll(() async {
    await loadTestFonts();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.empty();
  });

  testWidgets('CLI setup installs, updates, and confirms removal against the current host', (tester) async {
    usePhoneView(tester);
    String? version;
    final actions = <AgentCliAction>[];
    final installPending = Completer<void>();
    late BuildContext page;
    await tester.pumpWidget(testApp(
      Builder(
        builder: (context) {
          page = context;
          return Scaffold(
            body: FilledButton(
              onPressed: () => showAgentCliSetupSheet(context, agentId: 'codex'),
              child: const Text('open CLI'),
            ),
          );
        },
      ),
      overrides: [
        ..._baseOverrides(managedCatalog: () => [
          _dshOnly,
          AgentConversationAgent(
            id: 'codex',
            cli: true,
            installed: version != null,
            cliManagement: AgentCliManagement(
              managed: version != null,
              version: version,
              actions: version == null
                  ? {AgentCliAction.install}
                  : {AgentCliAction.update, AgentCliAction.uninstall},
            ),
          ),
        ]),
        agentCliManagementProvider.overrideWith((ref) => (agent, action) async {
          expect(agent, 'codex');
          actions.add(action);
          version = switch (action) {
            AgentCliAction.install => '1.0.0',
            AgentCliAction.update => '1.1.0',
            AgentCliAction.uninstall => null,
          };
          if (action == AgentCliAction.install) await installPending.future;
          ref.invalidate(agentConversationCatalogProvider);
        }),
      ],
    ));
    await _tapVisible(tester, find.text('open CLI'));
    final l10n = page.l10n;
    final install = find.byKey(const ValueKey('agent-cli-install'));
    final update = find.byKey(const ValueKey('agent-cli-update'));
    final uninstall = find.byKey(const ValueKey('agent-cli-uninstall'));
    await _tapVisible(tester, install);
    expect(tester.widget<ListPageRow>(install).onTap, isNull);
    expect(actions, [AgentCliAction.install]);
    installPending.complete();
    await pumpFrames(tester, 8);
    expect(tester.widget<ListPageRow>(update).subtitle, '1.0.0');
    await _tapVisible(tester, update);
    expect(tester.widget<ListPageRow>(update).subtitle, '1.1.0');
    await _tapVisible(tester, uninstall);
    expect(actions, [AgentCliAction.install, AgentCliAction.update]);
    await _tapVisible(tester, find.text(l10n.commonCancel));
    expect(tester.widget<ListPageRow>(uninstall).onTap, isNotNull);
    await _tapVisible(tester, uninstall);
    await _tapVisible(tester, find.widgetWithText(FilledButton, l10n.agentCliUninstall));
    expect(actions, AgentCliAction.values);
    expect(install, findsOneWidget);

    version = '1.1.0';
    final container = ProviderScope.containerOf(page, listen: false);
    container.invalidate(agentConversationCatalogProvider);
    await pumpFrames(tester, 8);
    await _tapVisible(tester, uninstall);
    container.read(activeHostProvider.notifier).select(_hostB);
    await pumpFrames(tester, 8);
    await _tapVisible(tester, find.widgetWithText(FilledButton, l10n.agentCliUninstall));
    expect(actions, AgentCliAction.values, reason: 'an open confirmation cannot uninstall on a different host');
    expect(version, '1.1.0');
  });

  for (final mode in [_CatalogMode.dshOnly, _CatalogMode.offlineError]) {
    testWidgets('an open Codex action uses the latest host catalog ($mode)', (tester) async {
      usePhoneView(tester);
      await tester.pumpWidget(testApp(
        const AgentsSettingsPage(),
        overrides: _baseOverrides(initialCatalog: _CatalogMode.withCodex),
      ));
      await pumpFrames(tester, 8);
      final page = tester.element(find.byType(AgentsSettingsPage));
      final container = ProviderScope.containerOf(page, listen: false);
      await _tapVisible(tester, find.byKey(AgentsSettingsPage.availableAgentRowKey('codex')));
      container.read(_catalogModeProvider.notifier).set(mode);
      await pumpFrames(tester, 8);
      await _tapVisible(tester, find.text(page.l10n.commonNewChat).hitTestable());
      expect(container.read(agentWorkbenchProvider).tabs, isEmpty);
      expect(find.byKey(AgentCliSetupSheet.sheetKey), findsOneWidget);
    });
  }

  group('AgentLaunchSheet fixed header action and offline/DSH-only/legacy discovery', () {
    for (final (locale, expectedLabel) in const [(Locale('zh'), '管理智能体'), (Locale('en'), 'Manage agents')]) {
      testWidgets('renders one visible labeled Manage agents action in fixed header with no duplicate footer (${locale.languageCode}, 1.3x on 360dp)', (
        tester,
      ) async {
        tester.view.devicePixelRatio = 2;
        tester.view.physicalSize = const Size(720, 1600);
        tester.view.padding = const FakeViewPadding(top: 48, bottom: 32);
        tester.view.viewPadding = const FakeViewPadding(top: 48, bottom: 32);
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          ProviderScope(
            overrides: _baseOverrides(initialCatalog: _CatalogMode.dshOnly),
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: testTheme(Brightness.light),
              locale: locale,
              supportedLocales: AppLocale.supported,
              localizationsDelegates: L10n.localizationsDelegates,
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.3)),
                child: child!,
              ),
              home: Builder(
                builder: (context) => Scaffold(
                  body: FilledButton(
                    onPressed: () => showAgentLaunchSheet(context),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          ),
        );
        await pumpFrames(tester, 4);

        await tester.tap(find.text('open'));
        await pumpFrames(tester, 8);

        final headerBtn = find.byKey(AgentLaunchSheet.manageAgentsHeaderButtonKey);
        expect(headerBtn, findsOneWidget);
        expect(find.ancestor(of: headerBtn, matching: find.byType(SheetTitleBar)), findsOneWidget);
        expect(find.ancestor(of: headerBtn, matching: find.byType(SingleChildScrollView)), findsNothing);
        expect(find.descendant(of: headerBtn, matching: find.text(expectedLabel)), findsOneWidget);
        // Exactly one Manage agents label across the whole sheet (no duplicate footer row).
        expect(find.text(expectedLabel), findsOneWidget);
        expect(tester.getRect(headerBtn).height, greaterThanOrEqualTo(48.0));
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('offline/error and loading keep external CLIs discoverable neutrally without duplicate error subtitles or absent claims; DSH-only & legacy keep real detection state', (
      tester,
    ) async {
      usePhoneView(tester);
      final pending = Completer<List<AgentConversationAgent>?>();
      await tester.pumpWidget(
        testApp(
          Builder(
            builder: (context) => Scaffold(
              body: FilledButton(
                onPressed: () => showAgentLaunchSheet(context),
                child: const Text('open'),
              ),
            ),
          ),
          overrides: _baseOverrides(initialCatalog: _CatalogMode.offlineError, pendingCatalog: pending),
        ),
      );
      await pumpFrames(tester, 4);
      final container = ProviderScope.containerOf(tester.element(find.text('open')), listen: false);

      await tester.tap(find.text('open'));
      await pumpFrames(tester, 8);

      // Offline/error: known external CLIs stay discoverable under neutral heading with ONE shared error status.
      expect(find.text('智能体'), findsOneWidget);
      expect(find.text('没能检测当前主机上的外部智能体'), findsOneWidget);
      expect(find.text('其他 CLI（需配置）'), findsNothing);
      expect(find.textContaining('尚未检测到'), findsNothing);
      for (final (id, name) in const [
        ('claude', 'Claude Code'),
        ('codex', 'Codex'),
        ('antigravity', 'Antigravity'),
      ]) {
        final row = find.byKey(AgentLaunchSheet.unavailableAgentTileKey(id));
        expect(row, findsOneWidget);
        expect(find.descendant(of: row, matching: find.text(name)), findsOneWidget);
        expect(tester.widget<ListPageRow>(row).subtitle, isNull);
      }

      // Tapping an unverified CLI opens setup/help with one shared error status and no fake launch or absent claim.
      await _tapVisible(tester, find.byKey(AgentLaunchSheet.unavailableAgentTileKey('codex')));
      expect(find.byType(AgentCliSetupSheet), findsOneWidget);
      final setupSheet = find.byType(AgentCliSetupSheet);
      expect(find.descendant(of: setupSheet, matching: find.text('没能检测当前主机上的外部智能体')), findsOneWidget);
      expect(find.descendant(of: setupSheet, matching: find.textContaining('尚未检测到')), findsNothing);
      expect(find.byKey(AgentCliSetupSheet.launchNowButtonKey), findsNothing);
      Navigator.of(tester.element(setupSheet)).pop();
      await pumpFrames(tester, 6);

      // Loading: external CLIs stay discoverable with ONE shared checking status and no absent claim.
      container.read(_catalogModeProvider.notifier).set(_CatalogMode.loading);
      await pumpFrames(tester, 6);
      expect(find.text('正在检测当前主机上的智能体…'), findsOneWidget);
      expect(find.textContaining('尚未检测到'), findsNothing);
      expect(find.byKey(AgentLaunchSheet.unavailableAgentTileKey('claude')), findsOneWidget);

      // Positive DSH-only catalog: shows real installation state (needs setup + not detected).
      container.read(_catalogModeProvider.notifier).set(_CatalogMode.dshOnly);
      await pumpFrames(tester, 6);
      expect(find.byKey(AgentLaunchSheet.agentTileKey('dsh')), findsOneWidget);
      expect(find.text('其他 CLI（需配置）'), findsOneWidget);
      expect(find.text('当前可使用 DSH。要使用其他智能体，请在下方选择并配置。'), findsOneWidget);
      final dshOnlyCodex = find.byKey(AgentLaunchSheet.unavailableAgentTileKey('codex'));
      expect(tester.widget<ListPageRow>(dshOnlyCodex).subtitle, contains('尚未检测到'));

      // Legacy host (null catalog): native fallback + discoverable CLIs needing setup.
      container.read(_catalogModeProvider.notifier).set(_CatalogMode.legacyNull);
      await pumpFrames(tester, 6);
      expect(find.byKey(AgentLaunchSheet.fallbackNativeButtonKey), findsOneWidget);
      expect(find.text('其他 CLI（需配置）'), findsOneWidget);
      expect(find.byKey(AgentLaunchSheet.unavailableAgentTileKey('codex')), findsOneWidget);

      // Real detected CLI moves Codex into runnable agents with its real model.
      container.read(_catalogModeProvider.notifier).set(_CatalogMode.withCodex);
      await pumpFrames(tester, 6);
      expect(find.byKey(AgentLaunchSheet.agentTileKey('codex')), findsOneWidget);
      expect(find.byKey(AgentLaunchSheet.unavailableAgentTileKey('codex')), findsNothing);
      expect(find.text('supported'), findsOneWidget);
    });
  });

  group('Explicit workspace propagation through picker -> Settings / setup -> launch', () {
    testWidgets('preserves explicit workspace through picker -> Settings -> launch and returns launched agent id', (
      tester,
    ) async {
      usePhoneView(tester);
      const ws1 = Workspace(workspaceId: 'ws-explicit', title: 'Explicit Repo', path: '/repo/explicit', sessionIds: []);
      final prefs = _RecordingWorkspacePrefs();
      String? pickedResult;

      await tester.pumpWidget(
        testApp(
          Builder(
            builder: (context) => Scaffold(
              body: FilledButton(
                onPressed: () async {
                  pickedResult = await showAgentLaunchSheet(context, workspace: ws1);
                },
                child: const Text('open-ws'),
              ),
            ),
          ),
          overrides: _baseOverrides(
            initialCatalog: _CatalogMode.dshOnly,
            workspacePrefs: prefs,
            workspaces: const [ws1],
          ),
        ),
      );
      await pumpFrames(tester, 4);
      final container = ProviderScope.containerOf(tester.element(find.text('open-ws')), listen: false);
      await container.read(agentLaunchProfilesProvider.notifier).save(
            const AgentLaunchProfile(
              id: 'p-dsh',
              name: 'Workspace Assistant',
              agent: 'dsh',
              preset: 'minimal',
            ),
          );
      await pumpFrames(tester, 4);

      await tester.tap(find.text('open-ws'));
      await pumpFrames(tester, 8);
      expect(prefs.selectedIds, isEmpty);

      // Open Settings › Agents from the fixed picker header, then launch the saved profile there.
      await _tapVisible(tester, find.byKey(AgentLaunchSheet.manageAgentsHeaderButtonKey));
      expect(find.byType(AgentsSettingsPage), findsOneWidget);
      expect(prefs.selectedIds, isEmpty);

      await _tapVisible(tester, find.byKey(AgentsSettingsPage.profileLaunchButtonKey('p-dsh')));
      expect(find.byType(AgentsSettingsPage), findsNothing);
      expect(find.byKey(AgentLaunchSheet.sheetKey), findsNothing);

      expect(pickedResult, 'dsh');
      expect(prefs.selectedIds, ['ws-explicit']);
      final tab = container.read(agentWorkbenchProvider).activeTab!;
      expect(tab.displayName, 'Workspace Assistant');
      expect(tab.workspaceId, 'ws-explicit');
      expect(tab.cwd, '/repo/explicit');
    });

    testWidgets('preserves explicit workspace through picker -> CLI setup -> detected launch, and retires it on host switch', (
      tester,
    ) async {
      usePhoneView(tester);
      const ws1 = Workspace(workspaceId: 'ws-setup', title: 'Setup Repo', path: '/repo/setup', sessionIds: []);
      final prefs = _RecordingWorkspacePrefs();
      String? pickedResult;

      await tester.pumpWidget(
        testApp(
          Builder(
            builder: (context) => Scaffold(
              body: FilledButton(
                onPressed: () async {
                  pickedResult = await showAgentLaunchSheet(context, workspace: ws1);
                },
                child: const Text('open-setup'),
              ),
            ),
          ),
          overrides: _baseOverrides(
            initialCatalog: _CatalogMode.dshOnly,
            workspacePrefs: prefs,
            workspaces: const [ws1],
          ),
        ),
      );
      await pumpFrames(tester, 4);
      final container = ProviderScope.containerOf(tester.element(find.text('open-setup')), listen: false);

      // Path 1: picker -> missing Codex setup -> Codex becomes detected -> launch preserves ws1.
      await tester.tap(find.text('open-setup'));
      await pumpFrames(tester, 8);
      await _tapVisible(tester, find.byKey(AgentLaunchSheet.unavailableAgentTileKey('codex')));
      expect(find.byType(AgentCliSetupSheet), findsOneWidget);
      expect(find.byKey(AgentCliSetupSheet.launchNowButtonKey), findsNothing);

      container.read(_catalogModeProvider.notifier).set(_CatalogMode.withCodex);
      await pumpFrames(tester, 8);
      await _tapVisible(tester, find.byKey(AgentCliSetupSheet.launchNowButtonKey));

      expect(pickedResult, 'codex');
      expect(prefs.selectedIds, ['ws-setup']);
      final tab = container.read(agentWorkbenchProvider).activeTab!;
      expect(tab.agent, 'codex');
      expect(tab.model, 'supported');
      expect(tab.workspaceId, 'ws-setup');
      expect(tab.cwd, '/repo/setup');

      // Path 2: host switch while inside Settings › Agents retires host A's explicit workspace.
      prefs.selectedIds.clear();
      await prefs.select(null);
      prefs.selectedIds.clear();
      await tester.tap(find.text('open-setup'));
      await pumpFrames(tester, 8);
      await _tapVisible(tester, find.byKey(AgentLaunchSheet.manageAgentsHeaderButtonKey));
      expect(find.byType(AgentsSettingsPage), findsOneWidget);

      container.read(activeHostProvider.notifier).select(_hostB);
      await pumpFrames(tester, 6);
      await _tapVisible(tester, find.byKey(AgentsSettingsPage.availableAgentRowKey('codex')));
      await _tapVisible(tester, find.text('新对话'));

      expect(prefs.selectedIds, isEmpty);
      final hostBTab = container.read(agentWorkbenchProvider).activeTab!;
      expect(hostBTab.agent, 'codex');
      expect(hostBTab.workspaceId, isNull);
      expect(hostBTab.cwd, isNull);
    });
  });

  group('Settings search, named agent CRUD/edit/launch, visible name, and host/identity safety', () {
    testWidgets('settings search opens Agents manager; CRUD creates second-provider same-id + high + minimal named DSH assistant, edits, launches by visible name, and deletes', (
      tester,
    ) async {
      usePhoneView(tester);
      await tester.pumpWidget(
        testApp(
          const SettingsSearchPage(),
          overrides: _baseOverrides(initialCatalog: _CatalogMode.dshOnly),
        ),
      );
      await pumpFrames(tester, 6);
      final container = ProviderScope.containerOf(tester.element(find.byType(SettingsSearchPage)), listen: false);

      await tester.enterText(find.byKey(const ValueKey('settings-search-field')), '智能体');
      await pumpFrames(tester, 8);
      await _tapVisible(tester, find.widgetWithText(ListPageRow, '智能体'));
      expect(find.byType(AgentsSettingsPage), findsOneWidget);
      expect(find.byKey(AgentsSettingsPage.availableAgentRowKey('dsh')), findsOneWidget);

      // Create named DSH assistant with second provider's same-id model (high effort) + minimal preset.
      await _tapVisible(tester, find.byKey(AgentsSettingsPage.addButtonKey));
      expect(find.byType(AgentProfileFormPage), findsOneWidget);
      await tester.enterText(find.byKey(AgentProfileFormPage.nameFieldKey), 'Review the diff');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await pumpFrames(tester, 4);

      await _tapVisible(tester, find.byKey(AgentProfileFormPage.modelRowKey));
      await _tapVisible(tester, find.text('Second'));
      await _tapVisible(tester, find.byKey(const ValueKey('second\u0000same-id')));
      await _tapVisible(tester, find.text('高'));
      await _tapVisible(tester, find.widgetWithText(FilledButton, '保存').last);

      await _tapVisible(tester, find.byKey(AgentProfileFormPage.presetRowKey));
      await _tapVisible(tester, find.byKey(AgentProfileFormPage.presetOptionKey('minimal')));
      await _tapVisible(tester, find.byKey(AgentProfileFormPage.saveButtonKey));

      final saved = (await container.read(agentLaunchProfilesProvider.future)).single;
      expect(
        (saved.name, saved.agent, saved.selection?.provider, saved.selection?.model, saved.selection?.reasoningEffort, saved.preset),
        ('Review the diff', 'dsh', 'second', 'same-id', 'high', 'minimal'),
      );
      expect(find.text('Review the diff'), findsOneWidget);

      // Edit visible name and verify persistence.
      await _tapVisible(tester, find.byKey(AgentsSettingsPage.profileRowKey(saved.id)));
      await tester.enterText(find.byKey(AgentProfileFormPage.nameFieldKey), 'Code Reviewer');
      await _tapVisible(tester, find.byKey(AgentProfileFormPage.saveButtonKey));
      expect(find.text('Code Reviewer'), findsOneWidget);

      // Launch from AgentsSettingsPage preserves visible name, second provider routing, and preset.
      await _tapVisible(tester, find.byKey(AgentsSettingsPage.profileLaunchButtonKey(saved.id)));
      final tab = container.read(agentWorkbenchProvider).activeTab!;
      expect(
        (tab.displayName, tab.agent, tab.draftModel?.provider, tab.draftModel?.model, tab.draftModel?.reasoningEffort, tab.draftPreset),
        ('Code Reviewer', 'dsh', 'second', 'same-id', 'high', 'minimal'),
      );

      // Re-open manager, delete via confirmation dialog, verify durable removal.
      await _tapVisible(tester, find.widgetWithText(ListPageRow, '智能体'));
      await _tapVisible(tester, find.byKey(AgentsSettingsPage.profileDeleteButtonKey(saved.id)));
      expect(find.byType(AlertDialog), findsOneWidget);
      await _tapVisible(tester, find.widgetWithText(FilledButton, '删除'));
      expect(await container.read(agentLaunchProfilesProvider.future), isEmpty);
    });

    testWidgets('expired external model, offline state, and host/identity switches stay isolated and truthful', (
      tester,
    ) async {
      usePhoneView(tester);
      const staleExternal = AgentLaunchProfile(
        id: 'named-codex',
        name: 'Saved runner',
        agent: 'codex',
        model: 'expired',
      );

      await tester.pumpWidget(
        testApp(
          const AgentsSettingsPage(),
          overrides: _baseOverrides(initialCatalog: _CatalogMode.dshOnly),
        ),
      );
      await pumpFrames(tester, 6);
      final container = ProviderScope.containerOf(tester.element(find.byType(AgentsSettingsPage)), listen: false);
      await container.read(agentLaunchProfilesProvider.notifier).save(staleExternal);
      await pumpFrames(tester, 6);

      // DSH-only vs detected-with-expired-model vs offline report distinct profile states; offline keeps CLIs discoverable.
      final row = find.byKey(AgentsSettingsPage.profileRowKey(staleExternal.id));
      String rowText() =>
          tester.widgetList<Text>(find.descendant(of: row, matching: find.byType(Text))).map((t) => t.data ?? '').join(' / ');
      final absentCopy = rowText();
      container.read(_catalogModeProvider.notifier).set(_CatalogMode.withCodex);
      await pumpFrames(tester, 8);
      final expiredCopy = rowText();
      container.read(_catalogModeProvider.notifier).set(_CatalogMode.offlineError);
      await pumpFrames(tester, 8);
      final offlineCopy = rowText();

      expect(expiredCopy, contains('expired'));
      expect(absentCopy, isNot(expiredCopy));
      expect(offlineCopy, isNot(absentCopy));
      expect(find.byKey(AgentsSettingsPage.unavailableAgentRowKey('codex')), findsOneWidget);
      expect(tester.widget<ListPageRow>(find.byKey(AgentsSettingsPage.unavailableAgentRowKey('codex'))).subtitle, isNull);

      // Opening setup on absent CLI then detecting CLI with expired model cannot launch generic CLI;
      // switching identity on same host blocks launch and hides old profile name.
      container.read(_catalogModeProvider.notifier).set(_CatalogMode.dshOnly);
      await pumpFrames(tester, 6);
      await _tapVisible(tester, find.byKey(AgentsSettingsPage.profileLaunchButtonKey(staleExternal.id)));
      expect(find.byType(AgentCliSetupSheet), findsOneWidget);

      container.read(_catalogModeProvider.notifier).set(_CatalogMode.withCodex);
      await pumpFrames(tester, 8);
      expect(find.byKey(AgentCliSetupSheet.launchNowButtonKey), findsNothing);
      expect(find.byKey(AgentCliSetupSheet.editExpiredProfileButtonKey), findsOneWidget);
      expect(container.read(agentWorkbenchProvider).activeTab, isNull);

      container.read(_identityGenProvider.notifier).set(1);
      await pumpFrames(tester, 8);
      final sheet = find.byType(AgentCliSetupSheet);
      final copy = tester
          .widgetList<Text>(find.descendant(of: sheet, matching: find.byType(Text)))
          .map((t) => t.data ?? '')
          .join(' / ');
      expect(find.byKey(AgentCliSetupSheet.launchNowButtonKey), findsNothing);
      expect(copy, isNot(contains('Saved runner')));
      expect(copy, isNot(contains('尚未检测到此 CLI')));
    });

    testWidgets('HomeAgentFirstEntryPicker surfaces named DSH assistant on DSH-only host by visible name and launches it', (
      tester,
    ) async {
      usePhoneView(tester);
      await tester.pumpWidget(
        testApp(
          const Scaffold(body: Center(child: HomeAgentFirstEntryPicker())),
          overrides: _baseOverrides(initialCatalog: _CatalogMode.dshOnly),
        ),
      );
      await pumpFrames(tester, 6);
      final container = ProviderScope.containerOf(tester.element(find.byType(HomeAgentFirstEntryPicker)), listen: false);

      // Hidden on DSH-only host with zero custom profiles.
      expect(find.byKey(HomeAgentFirstEntryPicker.pickerKey), findsNothing);

      await container.read(agentLaunchProfilesProvider.notifier).save(
            const AgentLaunchProfile(
              id: 'home-dsh',
              name: 'My Reviewer',
              agent: 'dsh',
              preset: 'minimal',
            ),
          );
      await pumpFrames(tester, 6);

      expect(find.byKey(HomeAgentFirstEntryPicker.pickerKey), findsOneWidget);
      final chip = find.byKey(HomeAgentFirstEntryPicker.profileChipKey('home-dsh'));
      expect(chip, findsOneWidget);
      expect(find.descendant(of: chip, matching: find.text('My Reviewer')), findsOneWidget);

      await tester.tap(chip);
      await pumpFrames(tester, 6);
      final tab = container.read(agentWorkbenchProvider).activeTab!;
      expect(tab.displayName, 'My Reviewer');
      expect(tab.agent, 'dsh');
      expect(tab.draftPreset, 'minimal');
    });

    testWidgets('pre-configuring a pending CLI profile saves without invented models, opens docs safely, and activates when detected', (
      tester,
    ) async {
      usePhoneView(tester);
      final openedUrls = <Uri>[];
      await tester.pumpWidget(
        testApp(
          Builder(
            builder: (context) => Scaffold(
              body: FilledButton(
                onPressed: () => showAgentLaunchSheet(context),
                child: const Text('open'),
              ),
            ),
          ),
          overrides: [
            ..._baseOverrides(initialCatalog: _CatalogMode.dshOnly),
            starLinkOpenerProvider.overrideWithValue((uri) async {
              openedUrls.add(uri);
              return true;
            }),
          ],
        ),
      );
      await pumpFrames(tester, 4);
      final container = ProviderScope.containerOf(tester.element(find.text('open')), listen: false);

      // Open chooser -> Manage agents -> Add pending Codex profile before CLI installation.
      await tester.tap(find.text('open'));
      await pumpFrames(tester, 8);
      await _tapVisible(tester, find.byKey(AgentLaunchSheet.manageAgentsHeaderButtonKey));
      await _tapVisible(tester, find.byKey(AgentsSettingsPage.addRowKey));
      expect(find.byType(AgentProfileFormPage), findsOneWidget);

      await tester.enterText(find.byKey(AgentProfileFormPage.nameFieldKey), 'Codex Reviewer');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await pumpFrames(tester, 4);
      await _tapVisible(tester, find.byKey(AgentProfileFormPage.agentOptionKey('codex')));
      // Pending CLI never fabricates a model picker row.
      expect(find.byKey(AgentProfileFormPage.modelRowKey), findsNothing);
      await _tapVisible(tester, find.byKey(AgentProfileFormPage.saveButtonKey));

      final saved = (await container.read(agentLaunchProfilesProvider.future)).single;
      expect((saved.name, saved.agent, saved.model), ('Codex Reviewer', 'codex', null));

      // Pop back from Settings › Agents to the live chooser: pending entry is immediately shown.
      Navigator.of(tester.element(find.byType(AgentsSettingsPage))).pop();
      await pumpFrames(tester, 8);
      expect(find.byKey(AgentLaunchSheet.sheetKey), findsOneWidget);
      final pendingRow = find.byKey(AgentLaunchSheet.profileTileKey(saved.id));
      expect(pendingRow, findsOneWidget);
      expect(find.descendant(of: pendingRow, matching: find.text('Codex Reviewer')), findsOneWidget);

      // Tapping pending row opens CLI setup sheet (never fake launches) and docs link opens official URL safely.
      await _tapVisible(tester, pendingRow);
      expect(find.byType(AgentCliSetupSheet), findsOneWidget);
      expect(container.read(agentWorkbenchProvider).activeTab, isNull);
      await _tapVisible(tester, find.byKey(AgentCliSetupSheet.docsButtonKey));
      expect(openedUrls, [Uri.parse('https://developers.openai.com/codex/cli/')]);

      // Close setup sheet, host detects Codex -> the SAME saved profile activates and launches directly.
      Navigator.of(tester.element(find.byType(AgentCliSetupSheet))).pop();
      await pumpFrames(tester, 6);
      container.read(_catalogModeProvider.notifier).set(_CatalogMode.withCodex);
      await pumpFrames(tester, 8);

      await _tapVisible(tester, find.byKey(AgentLaunchSheet.profileTileKey(saved.id)));
      expect(find.byKey(AgentLaunchSheet.sheetKey), findsNothing);
      final tab = container.read(agentWorkbenchProvider).activeTab!;
      expect((tab.displayName, tab.agent, tab.model), ('Codex Reviewer', 'codex', 'supported'));
    });

    testWidgets('stale profile launch in AgentLaunchSheet keeps chooser open with localized recovery notice', (
      tester,
    ) async {
      usePhoneView(tester);
      await tester.pumpWidget(
        testApp(
          Builder(
            builder: (context) => Scaffold(
              body: FilledButton(
                onPressed: () => showAgentLaunchSheet(context),
                child: const Text('open'),
              ),
            ),
          ),
          overrides: _baseOverrides(initialCatalog: _CatalogMode.withCodex),
        ),
      );
      await pumpFrames(tester, 4);
      final container = ProviderScope.containerOf(tester.element(find.text('open')), listen: false);
      await container.read(agentLaunchProfilesProvider.notifier).save(
            const AgentLaunchProfile(
              id: 'stale-codex',
              name: 'Retired Model Runner',
              agent: 'codex',
              model: 'retired-model',
            ),
          );
      await pumpFrames(tester, 4);

      await tester.tap(find.text('open'));
      await pumpFrames(tester, 8);
      await _tapVisible(tester, find.byKey(AgentLaunchSheet.profileTileKey('stale-codex')));

      expect(find.byKey(AgentLaunchSheet.sheetKey), findsOneWidget);
      expect(find.byKey(AgentLaunchSheet.launchErrorKey), findsOneWidget);
      expect(container.read(agentWorkbenchProvider).activeTab, isNull);
    });

    testWidgets('AgentProfileFormPage blocks cross-host writes when switching from verified host A to verified host B', (
      tester,
    ) async {
      usePhoneView(tester);
      await tester.pumpWidget(
        testApp(
          const AgentsSettingsPage(),
          overrides: _baseOverrides(initialCatalog: _CatalogMode.dshOnly),
        ),
      );
      await pumpFrames(tester, 6);
      final container = ProviderScope.containerOf(tester.element(find.byType(AgentsSettingsPage)), listen: false);
      await container.read(agentLaunchProfilesProvider.notifier).save(
            const AgentLaunchProfile(id: 'host-a-only', name: 'Local Reviewer', agent: 'dsh'),
          );
      await pumpFrames(tester, 6);

      // Open edit form on host A, change name, then switch to verified host B.
      await _tapVisible(tester, find.byKey(AgentsSettingsPage.profileRowKey('host-a-only')));
      expect(find.byType(AgentProfileFormPage), findsOneWidget);
      await tester.enterText(find.byKey(AgentProfileFormPage.nameFieldKey), 'Leaked To B');
      await pumpFrames(tester, 4);

      container.read(activeHostProvider.notifier).select(_hostB);
      await pumpFrames(tester, 8);

      final saveBtn = tester.widget<FilledButton>(find.byKey(AgentProfileFormPage.saveButtonKey));
      expect(saveBtn.onPressed, isNull);
      expect(await container.read(agentLaunchProfilesProvider.future), isEmpty);

      // Switching back to host A preserves original saved entry unmodified.
      container.read(activeHostProvider.notifier).select(_hostA);
      await pumpFrames(tester, 8);
      final hostAProfiles = await container.read(agentLaunchProfilesProvider.future);
      expect(hostAProfiles.single.name, 'Local Reviewer');
    });

    testWidgets('SettingsScreen AI section keeps existing row order and opens AgentsSettingsPage', (tester) async {
      usePhoneView(tester);
      await tester.pumpWidget(
        testApp(
          const SettingsScreen(),
          overrides: [
            activeHostProvider.overrideWith(() => FixedActiveHost(HostRef.local)),
            hostsProvider.overrideWith(FixedHosts.new),
            localRuntimeProvider.overrideWith(
              () => FakeRuntime(const LocalRuntimeState(loaded: true, status: runningStatus)),
            ),
            settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true))),
          ],
        ),
      );
      await pumpFrames(tester, 6);

      final aiSection = find.byWidgetPredicate((w) => w is SettingsSection && w.title == 'AI');
      expect(aiSection, findsOneWidget);
      final tiles = tester
          .widgetList<SettingsTile>(find.descendant(of: aiSection, matching: find.byType(SettingsTile)))
          .map((t) => t.title ?? t.spot!.title(appL10n))
          .toList();
      expect(tiles, ['模型', '权限', '个性化', '智能体', '编排']);

      await _tapVisible(tester, find.descendant(of: aiSection, matching: find.text('智能体')));
      expect(find.byType(AgentsSettingsPage), findsOneWidget);
    });

    testWidgets('named draft displayName shows across ChatScreen header, tab bar, switcher, sidebar, and external view, and real titles supersede', (
      tester,
    ) async {
      usePhoneView(tester);
      final realSession = SessionSummary(
        sessionId: 's-real',
        updatedAt: DateTime.utc(2026, 11, 21, 12),
        running: false,
        blank: false,
        agentAvailable: false,
        cwd: '/repo/demo',
        projections: const SessionProjections(1, {'title': 'Real Native Title'}),
      );
      final realExtConv = AgentConversation(
        id: 'conv-ext',
        agent: 'claude',
        title: 'Real External Title',
        status: 'idle',
        cwd: '/repo/demo',
        updatedAt: DateTime.utc(2026, 11, 21, 12),
      );

      // 1. Named DSH draft in ChatScreen header, TabBar, and Tab Switcher; real session title supersedes.
      await tester.pumpWidget(
        testApp(
          ChatScreen(backdrop: false, onOpenDrawer: () {}),
          overrides: [
            ..._baseOverrides(initialCatalog: _CatalogMode.dshOnly),
            localRuntimeProvider.overrideWith(
              () => FakeRuntime(const LocalRuntimeState(loaded: true, status: runningStatus)),
            ),
            settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true))),
            sessionsProvider.overrideWith(() => FakeSessions([realSession])),
            currentSessionProvider.overrideWith(() => FakeCurrentSession(null)),
          ],
        ),
      );
      await pumpFrames(tester, 6);
      final chatContainer = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)), listen: false);
      final dshTabKey = chatContainer.read(agentWorkbenchProvider.notifier).newDraft(
            _dshOnly,
            displayName: 'Diff Auditor',
          );
      await pumpFrames(tester, 6);

      // Active tab cell + ChatHeader both resolve draft displayName.
      expect(
        find.descendant(of: find.byKey(AgentConversationTabBar.activeCellKey), matching: find.text('Diff Auditor')),
        findsOneWidget,
      );
      expect(find.text('Diff Auditor'), findsAtLeastNWidgets(2));

      // Open tab switcher sheet: shows named draft title.
      await _tapVisible(tester, find.byKey(AgentConversationTabBar.countButtonKey));
      expect(
        find.descendant(of: find.byKey(AgentConversationTabBar.sheetRowKey(dshTabKey)), matching: find.text('Diff Auditor')),
        findsOneWidget,
      );
      Navigator.of(tester.element(find.byKey(AgentConversationTabBar.sheetKey))).pop();
      await pumpFrames(tester, 6);

      // Binding real session title supersedes draft displayName.
      chatContainer.read(currentSessionProvider.notifier).select(realSession.sessionId, creatingDraftKey: dshTabKey);
      await pumpFrames(tester, 6);
      expect(
        find.descendant(
          of: find.byKey(AgentConversationTabBar.activeCellKey),
          matching: find.text('Real Native Title'),
        ),
        findsOneWidget,
      );
      expect(find.text('Diff Auditor'), findsNothing);

      // 2. Named external draft in AgentConversationView header/canvas & MixedConversationList sidebar; real title supersedes.
      const namedExtDraft = AgentConversationTab(
        key: 'ext-draft-1',
        agent: 'claude',
        displayName: 'Claude Reviewer',
      );
      final startedExtTab = AgentConversationTab(
        key: 'ext-draft-1',
        agent: 'claude',
        displayName: 'Claude Reviewer',
        conversation: realExtConv,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: Column(
              children: [
                Expanded(child: AgentConversationView(tab: namedExtDraft)),
                SizedBox(
                  height: 180,
                  child: MixedConversationList(
                    onOpenNative: (_) {},
                    onLongPressNative: (_) {},
                    onCloseDrawer: () {},
                    localTabs: const [namedExtDraft],
                    historyById: const {},
                  ),
                ),
              ],
            ),
          ),
          overrides: _baseOverrides(initialCatalog: _CatalogMode.dshOnly),
        ),
      );
      await pumpFrames(tester, 6);
      expect(
        find.descendant(
          of: find.byKey(AgentConversationView.headerKey('claude')),
          matching: find.text('Claude Reviewer'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(AgentConversationView.draftReadyCardKey),
          matching: find.text('Claude Reviewer'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(MixedConversationList.externalTileKey('tab:ext-draft-1')),
          matching: find.text('Claude Reviewer'),
        ),
        findsOneWidget,
      );

      // Once conversation receives a real title, it supersedes displayName everywhere.
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: Column(
              children: [
                Expanded(child: AgentConversationView(tab: startedExtTab)),
                SizedBox(
                  height: 180,
                  child: MixedConversationList(
                    onOpenNative: (_) {},
                    onLongPressNative: (_) {},
                    onCloseDrawer: () {},
                    localTabs: [startedExtTab],
                    historyById: {realExtConv.id: realExtConv},
                  ),
                ),
              ],
            ),
          ),
          overrides: _baseOverrides(initialCatalog: _CatalogMode.dshOnly),
        ),
      );
      await pumpFrames(tester, 6);
      expect(
        find.descendant(
          of: find.byKey(AgentConversationView.headerKey('claude')),
          matching: find.text('Real External Title'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(MixedConversationList.externalTileKey('tab:ext-draft-1')),
          matching: find.text('Real External Title'),
        ),
        findsOneWidget,
      );
      expect(find.text('Claude Reviewer'), findsNothing);
    });
  });
}
