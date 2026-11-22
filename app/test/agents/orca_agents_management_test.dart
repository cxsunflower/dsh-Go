// Widget and unit tests for the Orca-style vendor-agent management experience:
// * Real vendor enablement for installed CLI-only Gemini/OpenCode: absent rows
//   respect `catalog.enabled`, explicit `enabled: true/false` survives every
//   save, CLI-only vendors serialize with `surface: 'cli'` even when global
//   default is `'chat'`, and DSH built-in stays available with no false disable
//   or external vendor permissions.
// * Authoritative host catalog permissionModes & commandPreviews only (no
//   legacy fallback modes or fabricated CLI flags).
// * Fresh `installed && enabled` enforcement on picker, home picker, setup
//   sheet, and saved profile launch.
// * Visible localized failure + state restore on settings RPC failure,
//   including hydrate/reload races.
// * Narrow 360dp / 1.3x text scale layout stability.

import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/agent_launch_profiles.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/features_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/models_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/ui/agents/agent_cli_setup_sheet.dart';
import 'package:dsh_app/ui/agents/agent_launch_sheet.dart';
import 'package:dsh_app/ui/agents/agent_ui_preferences.dart';
import 'package:dsh_app/ui/agents/agents_settings_page.dart';
import 'package:dsh_client/dsh_client.dart' hide SettingsSection;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

import '../chat/support/harness.dart' show loadTestFonts, pumpFrames, testApp, testTheme, usePhoneView;
import '../phone/support.dart' show FixedActiveHost;

class _FakeVendorSettingsBackend implements AgentVendorSettingsBackend {
  _FakeVendorSettingsBackend(this.current, {this.onLoad, this.onSave});

  AgentVendorSettings? current;
  Future<AgentVendorSettings?> Function()? onLoad;
  Future<AgentVendorSettings?> Function(AgentVendorSettings settings)? onSave;
  final List<AgentVendorSettings> saved = [];

  @override
  Future<AgentVendorSettings?> load() async {
    if (onLoad != null) return onLoad!();
    return current;
  }

  @override
  Future<AgentVendorSettings?> save(AgentVendorSettings settings) async {
    saved.add(settings);
    if (onSave != null) return onSave!(settings);
    current = settings;
    return settings;
  }
}

const _dshAgent = AgentConversationAgent(
  id: 'dsh',
  chat: true,
  cli: false,
  installed: true,
  enabled: true,
  binary: 'dsh',
  commandPreviews: {'default': 'dsh'},
);

const _claudeAgent = AgentConversationAgent(
  id: 'claude',
  models: ['claude-sonnet-4-6', 'claude-opus-4-6'],
  model: 'claude-sonnet-4-6',
  chat: true,
  cli: true,
  installed: true,
  enabled: true,
  binary: 'claude',
  permissionModes: ['default', 'read-only', 'workspace-write'],
  commandPreviews: {
    'default': 'claude --permission-mode default',
    'read-only': 'claude --permission-mode plan',
    'workspace-write': 'claude --permission-mode acceptEdits',
  },
);

const _codexAgent = AgentConversationAgent(
  id: 'codex',
  models: ['gpt-5.4'],
  model: 'gpt-5.4',
  chat: true,
  cli: true,
  installed: true,
  enabled: true,
  binary: 'codex',
  permissionModes: ['default', 'read-only', 'workspace-write'],
  commandPreviews: {
    'default': 'codex',
    'read-only': 'codex --sandbox read-only',
    'workspace-write': 'codex --sandbox workspace-write',
  },
);

const _geminiCliOnly = AgentConversationAgent(
  id: 'gemini',
  chat: false,
  cli: true,
  installed: true,
  enabled: false,
  binary: 'gemini',
  permissionModes: ['default', 'plan'],
  commandPreviews: {
    'default': 'gemini',
    'plan': 'gemini --approval-mode plan',
  },
);

const _opencodeCliOnly = AgentConversationAgent(
  id: 'opencode',
  chat: false,
  cli: true,
  installed: true,
  enabled: false,
  binary: 'opencode',
  permissionModes: ['default'],
  commandPreviews: {'default': 'opencode'},
);

const _uninstalledCursor = AgentConversationAgent(
  id: 'cursor',
  chat: false,
  cli: true,
  installed: false,
  enabled: false,
  binary: 'cursor-agent',
);

const _legacyClaude = AgentConversationAgent(
  id: 'claude',
  models: ['claude-sonnet-4-6'],
  model: 'claude-sonnet-4-6',
  chat: true,
  cli: true,
  installed: true,
  enabled: true,
  binary: 'claude',
);

class _CatalogCtrl extends Notifier<List<AgentConversationAgent>> {
  _CatalogCtrl(this._initial);
  final List<AgentConversationAgent> _initial;

  @override
  List<AgentConversationAgent> build() => _initial;

  void set(List<AgentConversationAgent> next) => state = next;
}

final _mutableCatalogProvider = NotifierProvider<_CatalogCtrl, List<AgentConversationAgent>>(
  () => _CatalogCtrl(const [_dshAgent, _claudeAgent, _codexAgent, _uninstalledCursor]),
);

List<Override> _overrides(_FakeVendorSettingsBackend backend, {List<AgentConversationAgent>? catalog}) => [
  activeHostProvider.overrideWith(() => FixedActiveHost(HostRef.local)),
  activeConnectionProvider.overrideWithValue(const AsyncData(null)),
  readListIdentityProvider.overrideWithValue(const ReadListIdentity('local:test')),
  verifiedHostPreferenceIdentityProvider.overrideWithValue(const ReadListIdentity('local:test')),
  agentVendorSettingsBackendProvider.overrideWithValue(backend),
  _mutableCatalogProvider.overrideWith(
    () => _CatalogCtrl(catalog ?? const [_dshAgent, _claudeAgent, _codexAgent, _uninstalledCursor]),
  ),
  agentConversationCatalogProvider.overrideWith((ref) async => ref.watch(_mutableCatalogProvider)),
  currentModelCatalogProvider.overrideWithValue(null),
  modelCatalogProvider.overrideWith((_) async => null),
  agentPresetsProvider.overrideWith((_) async => const []),
];

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  expect(finder, findsAtLeastNWidgets(1));
  final target = finder.first;
  if (target.hitTestable().evaluate().isEmpty) {
    await Scrollable.ensureVisible(tester.element(target), alignment: 0.5);
    await pumpFrames(tester, 4);
  }
  await tester.tap(target);
  await pumpFrames(tester, 8);
}

void main() {
  setUpAll(() async {
    await loadTestFonts();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.empty();
  });

  group('AgentUiPreferences serialization & real vendor enablement', () {
    test('respects catalog.enabled for absent rows, preserves explicit true/false across saves, and uses supported CLI-only surface', () {
      final hydrated = AgentUiPreferences.fromVendorSettings(
        const AgentVendorSettings(defaultAgentId: 'dsh', defaultSurface: 'chat', vendors: {}),
      );

      // Absent host-backed settings MUST respect catalog.enabled (CLI-only gemini/opencode default false).
      expect(hydrated.isEnabled('dsh', agent: _dshAgent), isTrue);
      expect(hydrated.isEnabled('claude', agent: _claudeAgent), isTrue);
      expect(hydrated.isEnabled('gemini', agent: _geminiCliOnly), isFalse);
      expect(hydrated.isEnabled('opencode', agent: _opencodeCliOnly), isFalse);

      // Explicit opt-in for gemini + opencode while global defaultSurface is 'chat' MUST serialize
      // enabled: true with surface: 'cli' (supported surface) and NEVER emit 'dsh' in vendors.
      final optedIn = hydrated.copyWith(
        enabledOverrides: const {'gemini': true, 'opencode': true, 'codex': false},
      );
      final wire1 = optedIn.toVendorSettings(
        catalog: const [_dshAgent, _claudeAgent, _codexAgent, _geminiCliOnly, _opencodeCliOnly],
      );
      expect(wire1.defaultAgentId, 'dsh');
      expect(wire1.defaultSurface, 'chat');
      expect(wire1.vendors.containsKey('dsh'), isFalse);
      expect(wire1.vendors['gemini']?.enabled, isTrue);
      expect(wire1.vendors['gemini']?.surface, 'cli');
      expect(wire1.vendors['gemini']?.permissionMode, 'default');
      expect(wire1.vendors['opencode']?.enabled, isTrue);
      expect(wire1.vendors['opencode']?.surface, 'cli');
      expect(wire1.vendors['codex']?.enabled, isFalse);

      // Roundtrip through fromVendorSettings and a second save (e.g. toggling global surface to 'cli'
      // and back to 'chat') MUST preserve explicit enabled: true/false and CLI-only surface.
      final roundtripped = AgentUiPreferences.fromVendorSettings(wire1);
      expect(roundtripped.isEnabled('gemini', agent: _geminiCliOnly), isTrue);
      expect(roundtripped.isEnabled('opencode', agent: _opencodeCliOnly), isTrue);
      expect(roundtripped.isEnabled('codex', agent: _codexAgent), isFalse);

      final wireGlobalCli = roundtripped.copyWith(defaultSurface: 'cli').toVendorSettings(
        catalog: const [_dshAgent, _claudeAgent, _codexAgent, _geminiCliOnly, _opencodeCliOnly],
      );
      expect(wireGlobalCli.defaultAgentId, 'dsh');
      expect(wireGlobalCli.defaultSurface, 'cli');
      expect(wireGlobalCli.vendors.containsKey('dsh'), isFalse);
      expect(wireGlobalCli.vendors['gemini']?.enabled, isTrue);
      expect(wireGlobalCli.vendors['gemini']?.surface, 'cli');
      expect(wireGlobalCli.vendors['opencode']?.enabled, isTrue);
      expect(wireGlobalCli.vendors['opencode']?.surface, 'cli');
      expect(wireGlobalCli.vendors['codex']?.enabled, isFalse);

      final backToChat = AgentUiPreferences.fromVendorSettings(wireGlobalCli)
          .copyWith(defaultSurface: 'chat')
          .toVendorSettings(
            catalog: const [_dshAgent, _claudeAgent, _codexAgent, _geminiCliOnly, _opencodeCliOnly],
          );
      expect(backToChat.vendors['gemini']?.enabled, isTrue);
      expect(backToChat.vendors['gemini']?.surface, 'cli');
      expect(backToChat.vendors['opencode']?.enabled, isTrue);
      expect(backToChat.vendors['opencode']?.surface, 'cli');
      expect(backToChat.vendors['codex']?.enabled, isFalse);
    });

    test('never synthesizes legacy permission modes or fabricated command previews', () {
      const prefs = AgentUiPreferences();
      expect(prefs.permissionModeFor('dsh', agent: _dshAgent), isNull);
      expect(prefs.permissionModeFor('claude', agent: _legacyClaude), isNull);
      expect(agentCommandPreview(_legacyClaude, permissionMode: 'read-only'), isNull);
      expect(agentCommandPreview(_geminiCliOnly, permissionMode: 'plan'), 'gemini --approval-mode plan');
    });
  });

  testWidgets('open-mode cards, installed count, host command previews, default & enable switches persist via SDK', (
    tester,
  ) async {
    usePhoneView(tester);
    final backend = _FakeVendorSettingsBackend(const AgentVendorSettings());

    await tester.pumpWidget(testApp(const AgentsSettingsPage(), overrides: _overrides(backend)));
    await pumpFrames(tester, 10);

    // Installed count excludes uninstalled curated CLIs (dsh + claude + codex = 3).
    expect(find.byKey(AgentsSettingsPage.installedCountBadgeKey), findsOneWidget);
    expect(find.textContaining('3'), findsAtLeastNWidgets(1));
    expect(find.byKey(AgentsSettingsPage.availableAgentRowKey('cursor')), findsNothing);

    // Host-provided command preview renders directly (not fabricated).
    expect(find.textContaining('claude --permission-mode default'), findsOneWidget);

    // Switching global open mode to Terminal persists `defaultSurface: 'cli'` with `defaultAgentId: 'dsh'`
    // and never puts `'dsh'` inside `vendors`.
    await _tapVisible(tester, find.byKey(AgentsSettingsPage.openModeCliCardKey));
    expect(backend.saved.isNotEmpty, isTrue);
    expect(backend.saved.last.defaultSurface, 'cli');
    expect(backend.saved.last.defaultAgentId, 'dsh');
    expect(backend.saved.last.vendors.containsKey('dsh'), isFalse);

    // Setting Claude as default via `...` overflow sheet persists `defaultAgentId: 'claude'`.
    await _tapVisible(tester, find.byKey(AgentsSettingsPage.agentOverflowKey('claude')));
    await _tapVisible(tester, find.byKey(const ValueKey('agents-action-default-claude')));
    expect(backend.saved.last.defaultAgentId, 'claude');
    expect(backend.saved.last.vendors['claude']?.enabled, isTrue);
    expect(find.byKey(AgentsSettingsPage.agentDefaultBadgeKey('claude')), findsOneWidget);

    // Opening Command & Config sheet shows host permissionModes & updates preview on pick.
    await _tapVisible(tester, find.byKey(AgentsSettingsPage.agentOverflowKey('claude')));
    await _tapVisible(tester, find.byKey(const ValueKey('agents-action-config-claude')));
    await _tapVisible(tester, find.byKey(const ValueKey('agents-config-perm-claude-read-only')));
    expect(backend.saved.last.vendors['claude']?.permissionMode, 'read-only');
    expect(find.textContaining('claude --permission-mode plan'), findsAtLeastNWidgets(1));

    // Close sheet.
    Navigator.of(tester.element(find.byKey(const ValueKey('agents-config-perm-claude-read-only')))).pop();
    await pumpFrames(tester, 6);

    // Disabling Codex persists `enabled: false` on host while preserving Claude's explicit enable & permissionMode.
    await _tapVisible(tester, find.byKey(AgentsSettingsPage.agentEnableSwitchKey('codex')));
    expect(backend.saved.last.vendors['codex']?.enabled, isFalse);
    expect(backend.saved.last.vendors['claude']?.enabled, isTrue);
    expect(backend.saved.last.vendors['claude']?.permissionMode, 'read-only');
  });

  testWidgets('installed CLI-only Gemini and OpenCode start disabled, opt in with surface cli under global chat, and survive later saves', (
    tester,
  ) async {
    usePhoneView(tester);
    final backend = _FakeVendorSettingsBackend(
      const AgentVendorSettings(defaultAgentId: 'dsh', defaultSurface: 'chat', vendors: {}),
    );

    await tester.pumpWidget(
      testApp(
        const AgentsSettingsPage(),
        overrides: _overrides(
          backend,
          catalog: const [_dshAgent, _claudeAgent, _geminiCliOnly, _opencodeCliOnly],
        ),
      ),
    );
    await pumpFrames(tester, 10);

    // Absent host settings respect catalog.enabled: gemini & opencode switches start OFF.
    final geminiSwitch = tester.widget<Switch>(find.byKey(AgentsSettingsPage.agentEnableSwitchKey('gemini')));
    final opencodeSwitch = tester.widget<Switch>(find.byKey(AgentsSettingsPage.agentEnableSwitchKey('opencode')));
    expect(geminiSwitch.value, isFalse);
    expect(opencodeSwitch.value, isFalse);

    // Opt in Gemini while global surface is 'chat' -> host receives enabled: true, surface: 'cli'.
    await _tapVisible(tester, find.byKey(AgentsSettingsPage.agentEnableSwitchKey('gemini')));
    expect(backend.saved.last.defaultSurface, 'chat');
    expect(backend.saved.last.vendors['gemini']?.enabled, isTrue);
    expect(backend.saved.last.vendors['gemini']?.surface, 'cli');

    // Opt in OpenCode -> both Gemini and OpenCode remain explicitly enabled with surface 'cli'.
    await _tapVisible(tester, find.byKey(AgentsSettingsPage.agentEnableSwitchKey('opencode')));
    expect(backend.saved.last.vendors['gemini']?.enabled, isTrue);
    expect(backend.saved.last.vendors['gemini']?.surface, 'cli');
    expect(backend.saved.last.vendors['opencode']?.enabled, isTrue);
    expect(backend.saved.last.vendors['opencode']?.surface, 'cli');

    // Subsequent unrelated save (disable Claude) keeps Gemini and OpenCode enabled on 'cli'.
    await _tapVisible(tester, find.byKey(AgentsSettingsPage.agentEnableSwitchKey('claude')));
    expect(backend.saved.last.vendors['claude']?.enabled, isFalse);
    expect(backend.saved.last.vendors['gemini']?.enabled, isTrue);
    expect(backend.saved.last.vendors['gemini']?.surface, 'cli');
    expect(backend.saved.last.vendors['opencode']?.enabled, isTrue);
    expect(backend.saved.last.vendors['opencode']?.surface, 'cli');
  });

  testWidgets('DSH built-in has no false disable switch or vendor permissions; legacy host hides unavailable permission modes', (
    tester,
  ) async {
    usePhoneView(tester);
    final backend = _FakeVendorSettingsBackend(const AgentVendorSettings());

    await tester.pumpWidget(
      testApp(
        const AgentsSettingsPage(),
        overrides: _overrides(backend, catalog: const [_dshAgent, _legacyClaude]),
      ),
    );
    await pumpFrames(tester, 10);

    // DSH has no false disable switch and no Command & config action.
    expect(find.byKey(AgentsSettingsPage.agentEnableSwitchKey('dsh')), findsNothing);
    await _tapVisible(tester, find.byKey(AgentsSettingsPage.agentOverflowKey('dsh')));
    expect(find.byKey(const ValueKey('agents-action-config-dsh')), findsNothing);
    Navigator.of(tester.element(find.byKey(const ValueKey('agents-action-default-dsh')))).pop();
    await pumpFrames(tester, 6);

    // Legacy host Claude omits permissionModes & commandPreviews: config sheet MUST NOT show legacy modes.
    await _tapVisible(tester, find.byKey(AgentsSettingsPage.agentOverflowKey('claude')));
    await _tapVisible(tester, find.byKey(const ValueKey('agents-action-config-claude')));
    expect(find.byKey(const ValueKey('agents-config-perm-claude-default')), findsNothing);
    expect(find.byKey(const ValueKey('agents-config-perm-claude-read-only')), findsNothing);
    expect(find.byKey(const ValueKey('agents-config-perm-claude-workspace-write')), findsNothing);
    expect(find.textContaining('--permission-mode'), findsNothing);
    Navigator.of(tester.element(find.text('claude-sonnet-4-6').last)).pop();
    await pumpFrames(tester, 6);

    // Disabling the only external agent succeeds while DSH remains available.
    await _tapVisible(tester, find.byKey(AgentsSettingsPage.agentEnableSwitchKey('claude')));
    expect(backend.saved.last.vendors['claude']?.enabled, isFalse);
    expect(backend.saved.last.vendors.containsKey('dsh'), isFalse);
  });

  testWidgets('settings RPC failure shows visible localized failure and restores confirmed state, including reload race', (
    tester,
  ) async {
    usePhoneView(tester);
    final loadCompleter = Completer<AgentVendorSettings?>();
    var loadCount = 0;
    final saveCompleter = Completer<AgentVendorSettings?>();

    final backend = _FakeVendorSettingsBackend(
      const AgentVendorSettings(
        defaultAgentId: 'dsh',
        defaultSurface: 'chat',
        vendors: {
          'codex': AgentVendorPreference(enabled: true, surface: 'chat', permissionMode: 'default'),
        },
      ),
      onLoad: () async {
        loadCount++;
        if (loadCount == 2) return loadCompleter.future;
        return const AgentVendorSettings(
          defaultAgentId: 'dsh',
          defaultSurface: 'chat',
          vendors: {
            'codex': AgentVendorPreference(enabled: true, surface: 'chat', permissionMode: 'default'),
          },
        );
      },
      onSave: (_) => saveCompleter.future,
    );

    await tester.pumpWidget(
      testApp(
        const AgentsSettingsPage(),
        overrides: _overrides(backend, catalog: const [_dshAgent, _claudeAgent, _codexAgent]),
      ),
    );
    await pumpFrames(tester, 10);

    final container = ProviderScope.containerOf(tester.element(find.byType(AgentsSettingsPage)), listen: false);
    expect(tester.widget<Switch>(find.byKey(AgentsSettingsPage.agentEnableSwitchKey('codex'))).value, isTrue);

    // Tap Codex disable switch -> save is in flight; trigger reload race before save fails.
    await _tapVisible(tester, find.byKey(AgentsSettingsPage.agentEnableSwitchKey('codex')));
    container.invalidate(agentUiPreferencesProvider);
    await pumpFrames(tester, 4);

    // Reload finishes with authoritative host state (`codex.enabled == true`), then stale save fails.
    loadCompleter.complete(
      const AgentVendorSettings(
        defaultAgentId: 'dsh',
        defaultSurface: 'chat',
        vendors: {
          'codex': AgentVendorPreference(enabled: true, surface: 'chat', permissionMode: 'default'),
        },
      ),
    );
    saveCompleter.completeError(const DshRemoteException('agent-unavailable', 'save rejected'));
    await pumpFrames(tester, 10);

    // Visible localized failure SnackBar shown and confirmed host state (`codex.enabled == true`) restored.
    expect(find.text('没能保存智能体设置，已恢复之前的设置。'), findsOneWidget);
    expect(tester.widget<Switch>(find.byKey(AgentsSettingsPage.agentEnableSwitchKey('codex'))).value, isTrue);

    // Also verify failure inside modal Command & Config sheet shows inline error and restores permissionMode.
    backend.onSave = (_) async => throw const DshRemoteException('permission-mode-unsupported', 'rejected');
    await _tapVisible(tester, find.byKey(AgentsSettingsPage.agentOverflowKey('claude')));
    await _tapVisible(tester, find.byKey(const ValueKey('agents-action-config-claude')));
    await _tapVisible(tester, find.byKey(const ValueKey('agents-config-perm-claude-read-only')));
    expect(find.byKey(AgentsSettingsPage.configSaveErrorKey), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(AgentsSettingsPage.configSaveErrorKey),
        matching: find.text('没能保存智能体设置，已恢复之前的设置。'),
      ),
      findsOneWidget,
    );
    expect(container.read(agentUiPreferencesProvider).permissionModeFor('claude', agent: _claudeAgent), 'default');
  });

  testWidgets('picker, home picker, setup sheet, and saved profile launch enforce fresh installed + enabled state', (
    tester,
  ) async {
    usePhoneView(tester);
    final backend = _FakeVendorSettingsBackend(
      const AgentVendorSettings(
        defaultAgentId: 'claude',
        defaultSurface: 'cli',
        vendors: {
          'codex': AgentVendorPreference(enabled: false, surface: 'cli', permissionMode: 'default'),
        },
      ),
    );

    await tester.pumpWidget(
      testApp(
        const Scaffold(
          body: Column(
            children: [
              HomeAgentFirstEntryPicker(),
              Expanded(child: AgentLaunchSheet()),
            ],
          ),
        ),
        overrides: _overrides(
          backend,
          catalog: const [_dshAgent, _claudeAgent, _codexAgent, _geminiCliOnly, _uninstalledCursor],
        ),
      ),
    );
    await pumpFrames(tester, 10);

    final container = ProviderScope.containerOf(tester.element(find.byType(AgentLaunchSheet)), listen: false);
    await container.read(agentLaunchProfilesProvider.notifier).save(
          const AgentLaunchProfile(id: 'p-codex', name: 'Disabled Codex Runner', agent: 'codex', model: 'gpt-5.4'),
        );
    await container.read(agentLaunchProfilesProvider.notifier).save(
          const AgentLaunchProfile(id: 'p-claude', name: 'Live Claude Runner', agent: 'claude', model: 'claude-sonnet-4-6'),
        );
    await pumpFrames(tester, 8);

    // Picker + Home picker show only installed & enabled agents (dsh + claude);
    // disabled codex, absent-default-false CLI-only gemini, and uninstalled cursor are hidden.
    expect(find.byKey(AgentLaunchSheet.agentTileKey('dsh')), findsOneWidget);
    expect(find.byKey(AgentLaunchSheet.agentTileKey('claude')), findsOneWidget);
    expect(find.byKey(AgentLaunchSheet.agentTileKey('codex')), findsNothing);
    expect(find.byKey(AgentLaunchSheet.agentTileKey('gemini')), findsNothing);
    expect(find.byKey(AgentLaunchSheet.agentTileKey('cursor')), findsNothing);

    expect(find.byKey(HomeAgentFirstEntryPicker.agentChipKey('claude')), findsOneWidget);
    expect(find.byKey(HomeAgentFirstEntryPicker.agentChipKey('codex')), findsNothing);
    expect(find.byKey(HomeAgentFirstEntryPicker.agentChipKey('gemini')), findsNothing);
    expect(find.byKey(HomeAgentFirstEntryPicker.agentChipKey('cursor')), findsNothing);
    expect(find.byKey(HomeAgentFirstEntryPicker.profileChipKey('p-claude')), findsOneWidget);
    expect(find.byKey(HomeAgentFirstEntryPicker.profileChipKey('p-codex')), findsNothing);

    // Tapping disabled profile in AgentLaunchSheet opens AgentCliSetupSheet in disabled state (NO launch button).
    await _tapVisible(tester, find.byKey(AgentLaunchSheet.profileTileKey('p-codex')));
    expect(find.byType(AgentCliSetupSheet), findsOneWidget);
    expect(find.byKey(AgentCliSetupSheet.launchNowButtonKey), findsNothing);
    expect(find.byKey(AgentCliSetupSheet.manageAgentsButtonKey), findsOneWidget);
    expect(container.read(agentWorkbenchProvider).activeTab, isNull);
    Navigator.of(tester.element(find.byType(AgentCliSetupSheet))).pop();
    await pumpFrames(tester, 6);

    // Fresh check: if Claude becomes disabled in catalog right before tapping saved profile, launch fails gracefully.
    container.read(_mutableCatalogProvider.notifier).set(const [
      _dshAgent,
      AgentConversationAgent(
        id: 'claude',
        models: ['claude-sonnet-4-6'],
        model: 'claude-sonnet-4-6',
        chat: true,
        cli: true,
        installed: true,
        enabled: false,
      ),
    ]);
    await pumpFrames(tester, 6);
    expect(find.byKey(AgentLaunchSheet.agentTileKey('claude')), findsNothing);
    expect(find.byKey(HomeAgentFirstEntryPicker.profileChipKey('p-claude')), findsNothing);
    expect(container.read(agentWorkbenchProvider).activeTab, isNull);
  });

  testWidgets('AgentsSettingsPage renders without overflow on 360dp width at 1.3x text scale', (tester) async {
    tester.view.devicePixelRatio = 2;
    tester.view.physicalSize = const Size(720, 1600);
    tester.view.padding = const FakeViewPadding(top: 48, bottom: 32);
    tester.view.viewPadding = const FakeViewPadding(top: 48, bottom: 32);
    addTearDown(tester.view.reset);

    final backend = _FakeVendorSettingsBackend(const AgentVendorSettings());
    await tester.pumpWidget(
      ProviderScope(
        overrides: _overrides(backend),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: testTheme(Brightness.light),
          locale: const Locale('zh'),
          supportedLocales: AppLocale.supported,
          localizationsDelegates: L10n.localizationsDelegates,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.3)),
            child: child!,
          ),
          home: const AgentsSettingsPage(),
        ),
      ),
    );
    await pumpFrames(tester, 10);

    expect(tester.takeException(), isNull);
    expect(find.byKey(AgentsSettingsPage.pageKey), findsOneWidget);

    // Light theme preview cards MUST follow light brightness rather than hardcoding a dark surface.
    final termContainer = tester.widget<Container>(find.byKey(const ValueKey('agents-preview-terminal')));
    final chatContainer = tester.widget<Container>(find.byKey(const ValueKey('agents-preview-chat')));
    final termBg = (termContainer.decoration! as ShapeDecoration).color!;
    final chatBg = (chatContainer.decoration! as ShapeDecoration).color!;
    expect(termBg.computeLuminance(), greaterThan(0.5));
    expect(chatBg.computeLuminance(), greaterThan(0.5));
  });
}
