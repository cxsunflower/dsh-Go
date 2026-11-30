// Focused lifecycle tests for CLI install/update/uninstall started from the
// CLI setup sheet: the in-flight action survives dismissing and reopening the
// sheet for the same host and vendor, never leaks to another host, and clears
// on completion, failure, or a busy host.

import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/features_state.dart' show agentPresetsProvider;
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/models_state.dart' show currentModelCatalogProvider, modelCatalogProvider;
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/ui/agents/agent_cli_setup_sheet.dart';
import 'package:dsh_app/ui/common/list_page_row.dart';
import 'package:dsh_client/dsh_client.dart' hide SettingsSection;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

import '../chat/support/harness.dart' show loadTestFonts, pumpFrames, testApp, testCatalog, usePhoneView;

const _hostA = HostRef.local;
const _hostB = HostRef.ssh('remote-b');
const _dshOnly = AgentConversationAgent(id: 'dsh', chat: true, cli: false);

const installRowKey = ValueKey<String>('agent-cli-install');
const updateRowKey = ValueKey<String>('agent-cli-update');
const uninstallRowKey = ValueKey<String>('agent-cli-uninstall');

/// The host catalog row for a vendor whose CLI is managed by dsh-Go.
AgentConversationAgent _codex({String? version}) => AgentConversationAgent(
  id: 'codex',
  cli: true,
  installed: version != null,
  cliManagement: AgentCliManagement(
    managed: version != null,
    version: version,
    actions: version == null
        ? const {AgentCliAction.install}
        : const {AgentCliAction.update, AgentCliAction.uninstall},
  ),
);

class _HostCtrl extends ActiveHostController {
  @override
  HostRef build() => _hostA;

  @override
  void select(HostRef value) => state = value;
}

class _IdentityGenCtrl extends Notifier<int> {
  @override
  int build() => 0;
}

final _identityGenProvider = NotifierProvider<_IdentityGenCtrl, int>(_IdentityGenCtrl.new);

List<Override> _baseOverrides({
  required List<AgentConversationAgent> Function(HostRef host) catalog,
  required Future<void> Function(Ref ref, AgentCliAction action) manage,
}) => [
  activeHostProvider.overrideWith(_HostCtrl.new),
  activeConnectionProvider.overrideWithValue(const AsyncData(null)),
  readListIdentityProvider.overrideWith(
    (ref) => ReadListIdentity('${ref.watch(activeHostProvider).id}:${ref.watch(_identityGenProvider)}'),
  ),
  verifiedHostPreferenceIdentityProvider.overrideWith(
    (ref) => ReadListIdentity('${ref.watch(activeHostProvider).id}:${ref.watch(_identityGenProvider)}'),
  ),
  agentConversationCatalogProvider.overrideWith((ref) async => catalog(ref.watch(activeHostProvider))),
  agentCliManagementProvider.overrideWith(
    (ref) => (agent, action) async {
      expect(agent, 'codex');
      await manage(ref, action);
      ref.invalidate(agentConversationCatalogProvider);
    },
  ),
  currentModelCatalogProvider.overrideWithValue(testCatalog),
  modelCatalogProvider.overrideWith((_) async => testCatalog),
  agentPresetsProvider.overrideWith((_) async => null),
];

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

/// The working row of the open setup sheet, or null when nothing is running.
ListPageRow? _workingRow(WidgetTester tester) {
  final finder = find.byKey(AgentCliSetupSheet.workingRowKey);
  if (finder.evaluate().isEmpty) return null;
  return tester.widget<ListPageRow>(finder);
}

Widget _opener(String agentId, void Function(BuildContext context) capture) => Builder(
  builder: (context) {
    capture(context);
    return Scaffold(
      body: FilledButton(
        onPressed: () => showAgentCliSetupSheet(context, agentId: agentId),
        child: const Text('open CLI'),
      ),
    );
  },
);

void main() {
  setUpAll(() async {
    await loadTestFonts();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.empty();
  });

  testWidgets('a deferred install survives dismissing and reopening the setup sheet on the same host', (tester) async {
    usePhoneView(tester);
    String? version;
    final actions = <AgentCliAction>[];
    final install = Completer<void>();
    late BuildContext page;

    await tester.pumpWidget(
      testApp(
        _opener('codex', (context) => page = context),
        overrides: _baseOverrides(
          catalog: (host) => [_dshOnly, _codex(version: host == _hostA ? version : null)],
          manage: (ref, action) async {
            actions.add(action);
            // Like a real host: the installed version only changes once the
            // operation actually finishes.
            if (action == AgentCliAction.install) await install.future;
            version = switch (action) {
              AgentCliAction.install => '1.0.0',
              AgentCliAction.update => '1.1.0',
              AgentCliAction.uninstall => null,
            };
          },
        ),
      ),
    );
    await pumpFrames(tester, 4);
    final l10n = page.l10n;

    await _tapVisible(tester, find.text('open CLI'));
    await _tapVisible(tester, find.byKey(installRowKey));
    expect(actions, [AgentCliAction.install]);
    expect(_workingRow(tester)?.subtitle, l10n.agentCliInstall);
    expect(tester.widget<ListPageRow>(find.byKey(installRowKey)).onTap, isNull);

    // A duplicate tap on the disabled row starts nothing.
    await tester.tap(find.byKey(installRowKey), warnIfMissed: false);
    await pumpFrames(tester, 4);
    expect(actions, [AgentCliAction.install]);

    // Dismiss mid-operation; the sheet is gone and the operation still runs.
    Navigator.of(tester.element(find.byType(AgentCliSetupSheet))).pop();
    await pumpFrames(tester, 8);
    expect(find.byType(AgentCliSetupSheet), findsNothing);

    // Reopening on the same host and vendor shows the same real in-flight action
    // and keeps the duplicate install disabled.
    await _tapVisible(tester, find.text('open CLI'));
    expect(find.byType(AgentCliSetupSheet), findsOneWidget);
    expect(_workingRow(tester)?.subtitle, l10n.agentCliInstall);
    expect(
      tester.widget<ListPageRow>(find.byKey(installRowKey)).onTap,
      isNull,
      reason: 'a reopened sheet must not offer a second install for the same host',
    );
    await tester.tap(find.byKey(installRowKey), warnIfMissed: false);
    await pumpFrames(tester, 4);
    expect(actions, [AgentCliAction.install]);

    // The authoritative catalog result reaches the reopened sheet.
    install.complete();
    await pumpFrames(tester, 10);
    expect(_workingRow(tester), isNull);
    expect(tester.widget<ListPageRow>(find.byKey(updateRowKey)).subtitle, '1.0.0');
    expect(actions, [AgentCliAction.install]);

    // Controls recover: the next action runs normally.
    await _tapVisible(tester, find.byKey(updateRowKey));
    expect(actions, [AgentCliAction.install, AgentCliAction.update]);
    expect(tester.widget<ListPageRow>(find.byKey(updateRowKey)).subtitle, '1.1.0');
    expect(_workingRow(tester), isNull);
  });

  testWidgets('an in-flight operation is neither inherited by another host nor queued for it', (tester) async {
    usePhoneView(tester);
    String? hostAVersion;
    final actions = <AgentCliAction>[];
    final install = Completer<void>();
    late BuildContext page;

    await tester.pumpWidget(
      testApp(
        _opener('codex', (context) => page = context),
        overrides: _baseOverrides(
          catalog: (host) => [_dshOnly, _codex(version: host == _hostA ? hostAVersion : null)],
          manage: (ref, action) async {
            actions.add(action);
            if (action == AgentCliAction.install) {
              await install.future;
              hostAVersion = '1.0.0';
            }
          },
        ),
      ),
    );
    await pumpFrames(tester, 4);
    final container = ProviderScope.containerOf(page, listen: false);

    await _tapVisible(tester, find.text('open CLI'));
    await _tapVisible(tester, find.byKey(installRowKey));
    expect(actions, [AgentCliAction.install]);
    expect(_workingRow(tester), isNotNull);

    // Switching hosts retires the owner and hides the other host's status.
    container.read(activeHostProvider.notifier).select(_hostB);
    await pumpFrames(tester, 8);
    expect(_workingRow(tester), isNull);

    // A sheet opened on host B neither inherits host A's status nor the
    // operation: its own install stays available.
    Navigator.of(tester.element(find.byType(AgentCliSetupSheet))).pop();
    await pumpFrames(tester, 8);
    await _tapVisible(tester, find.text('open CLI'));
    expect(_workingRow(tester), isNull);
    expect(tester.widget<ListPageRow>(find.byKey(installRowKey)).onTap, isNotNull);

    // Host A's completion does not turn host B's catalog into an installed one.
    install.complete();
    await pumpFrames(tester, 10);
    expect(actions, [AgentCliAction.install]);
    expect(find.byKey(updateRowKey), findsNothing);
    expect(tester.widget<ListPageRow>(find.byKey(installRowKey)).subtitle, isNull);

    // Returning to host A shows the authoritative result of its own operation.
    container.read(activeHostProvider.notifier).select(_hostA);
    await pumpFrames(tester, 8);
    Navigator.of(tester.element(find.byType(AgentCliSetupSheet))).pop();
    await pumpFrames(tester, 8);
    await _tapVisible(tester, find.text('open CLI'));
    expect(_workingRow(tester), isNull);
    expect(tester.widget<ListPageRow>(find.byKey(updateRowKey)).subtitle, '1.0.0');
  });

  testWidgets('a busy host clears the in-flight action, reports it, and re-enables the controls', (tester) async {
    usePhoneView(tester);
    final actions = <AgentCliAction>[];
    final gates = <Completer<void>>[];
    late BuildContext page;

    await tester.pumpWidget(
      testApp(
        _opener('codex', (context) => page = context),
        overrides: _baseOverrides(
          catalog: (_) => [_dshOnly, _codex(version: '1.0.0')],
          manage: (ref, action) async {
            actions.add(action);
            final gate = Completer<void>();
            gates.add(gate);
            await gate.future;
          },
        ),
      ),
    );
    await pumpFrames(tester, 4);
    final l10n = page.l10n;

    await _tapVisible(tester, find.text('open CLI'));
    await _tapVisible(tester, find.byKey(updateRowKey));
    expect(actions, [AgentCliAction.update]);
    expect(_workingRow(tester)?.subtitle, l10n.agentCliUpdate);
    expect(tester.widget<ListPageRow>(find.byKey(updateRowKey)).onTap, isNull);
    expect(tester.widget<ListPageRow>(find.byKey(uninstallRowKey)).onTap, isNull);

    // The host says another change is already running.
    gates.single.completeError(const DshRemoteException('agent-cli-busy', 'busy'));
    await pumpFrames(tester, 4);
    expect(_workingRow(tester), isNull);
    expect(tester.widget<ListPageRow>(find.byKey(updateRowKey)).onTap, isNotNull);
    expect(tester.widget<ListPageRow>(find.byKey(uninstallRowKey)).onTap, isNotNull);
    expect(find.text(l10n.agentCliBusy), findsOneWidget);

    // An unexpected failure recovers the same way with the generic notice.
    await _tapVisible(tester, find.byKey(uninstallRowKey));
    await _tapVisible(tester, find.widgetWithText(FilledButton, l10n.agentCliUninstall));
    expect(actions, [AgentCliAction.update, AgentCliAction.uninstall]);
    gates.last.completeError(StateError('transport closed'));
    await pumpFrames(tester, 4);
    expect(_workingRow(tester), isNull);
    expect(find.text(l10n.agentCliFailed), findsOneWidget);
    expect(tester.widget<ListPageRow>(find.byKey(uninstallRowKey)).onTap, isNotNull);
  });

  testWidgets('install shows percentage progress from host status', (tester) async {
    usePhoneView(tester);
    final install = Completer<void>();
    var reported = 42;
    await tester.pumpWidget(
      testApp(
        _opener('codex', (_) {}),
        overrides: [
          ..._baseOverrides(
            catalog: (_) => [_dshOnly, _codex(version: null)],
            manage: (ref, action) => install.future,
          ),
          agentCliStatusProvider.overrideWithValue(
            (agent) async => AgentCliOperationStatus(
              agent: agent,
              active: true,
              action: AgentCliAction.install,
              progress: reported,
            ),
          ),
        ],
      ),
    );
    await pumpFrames(tester, 4);

    await _tapVisible(tester, find.text('open CLI'));
    await _tapVisible(tester, find.byKey(installRowKey));
    await tester.pump(const Duration(milliseconds: 400));
    await pumpFrames(tester, 4);

    expect(_workingRow(tester)?.value, '42%');
    expect(find.byKey(AgentCliSetupSheet.progressBarKey), findsOneWidget);

    install.complete();
    await pumpFrames(tester, 6);
    expect(_workingRow(tester), isNull);
  });
}
