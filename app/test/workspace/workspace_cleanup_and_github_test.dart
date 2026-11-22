// Unit and widget tests for:
// * Safe reviewable workspace cleanup preview & explicit selected-only removal
//   using `CollaborationCleanupItem` / `CollaborationCleanupResult` SDK types
// * Strict validation of `GitHubWorkspaceRef` (`https://github.com/<owner>/<repo>/(issues|pull)/<number>`)
// * Host-identity fencing (no host-id fallback when unverified), preference
//   hydration serialization, chooser reuse for GitHub ref dispatch, and zero
//   old-host draft/clipboard/provider traffic on host or identity switch.

import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/collaboration_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/star_prompt.dart' show starLinkOpenerProvider;
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/agents/agent_launch_sheet.dart';
import 'package:dsh_app/ui/workspace/github_work_page.dart';
import 'package:dsh_app/ui/workspace/workspace_cleanup_page.dart';
import 'package:dsh_client/dsh_client.dart' hide SettingsSection;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

import '../agents/collaboration_acceptance_support.dart';
import '../chat/support/harness.dart' show loadTestFonts, pumpFrames, testApp, usePhoneView;
import '../phone/support.dart' show FixedActiveHost;

class _FakeCleanupBackend implements WorkspaceCleanupBackend {
  _FakeCleanupBackend({this.items, this.executeError});

  List<CollaborationCleanupItem>? items;
  Object? executeError;
  int previewCalls = 0;
  final List<({String leadId, String requestId, List<String> taskIds})> executeCalls = [];

  @override
  Future<List<CollaborationCleanupItem>?> preview({required String leadId}) async {
    previewCalls++;
    return items;
  }

  @override
  Future<CollaborationCleanupResult?> execute({
    required String leadId,
    required String requestId,
    required List<String> taskIds,
  }) async {
    executeCalls.add((leadId: leadId, requestId: requestId, taskIds: List<String>.unmodifiable(taskIds)));
    if (executeError != null) throw executeError!;
    return CollaborationCleanupResult(
      items: [
        for (final id in taskIds)
          CollaborationCleanupItem(
            taskId: id,
            title: id,
            agent: 'codex',
            status: 'completed',
            cwd: '/tmp/$id',
            dirty: false,
            evaluation: 'removable',
            reason: 'clean finished worktree',
            outcome: 'removed',
          ),
      ],
    );
  }
}

class _FakeWorkspaces extends WorkspacesController {
  _FakeWorkspaces(this._initial, {this.onRemove});
  final List<Workspace> _initial;
  final Future<void> Function(String workspaceId)? onRemove;
  final List<String> removedIds = [];

  @override
  WorkspacesState build() => WorkspacesState(status: WorkspacesStatus.ready, workspaces: _initial);

  @override
  Future<void> remove(String workspaceId) async {
    if (onRemove != null) await onRemove!(workspaceId);
    removedIds.add(workspaceId);
    state = WorkspacesState(
      status: WorkspacesStatus.ready,
      workspaces: state.workspaces.where((w) => w.workspaceId != workspaceId).toList(),
    );
  }
}

class _SwitchableHostCtrl extends ActiveHostController {
  @override
  HostRef build() => HostRef.local;

  @override
  void select(HostRef value) => state = value;
}

class _SwitchableIdentityCtrl extends Notifier<ReadListIdentity?> {
  _SwitchableIdentityCtrl(this._initial);
  final ReadListIdentity? _initial;

  @override
  ReadListIdentity? build() => _initial;

  void set(ReadListIdentity? value) => state = value;
}

final _testIdentityProvider = NotifierProvider<_SwitchableIdentityCtrl, ReadListIdentity?>(
  () => _SwitchableIdentityCtrl(const ReadListIdentity('local:cleanup-test')),
);

List<Override> _cleanupOverrides(_FakeCleanupBackend backend, _FakeWorkspaces workspaces) => [
  activeHostProvider.overrideWith(() => FixedActiveHost(HostRef.local)),
  activeConnectionProvider.overrideWithValue(const AsyncData(null)),
  readListIdentityProvider.overrideWithValue(const ReadListIdentity('local:cleanup-test')),
  verifiedHostPreferenceIdentityProvider.overrideWithValue(const ReadListIdentity('local:cleanup-test')),
  workspaceCleanupBackendProvider.overrideWithValue(backend),
  workspacesProvider.overrideWith(() => workspaces),
  agentConversationCatalogProvider.overrideWith((_) async => const [AgentConversationAgent(id: 'dsh')]),
];

void main() {
  setUpAll(() async {
    await loadTestFonts();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.empty();
  });

  group('WorkspaceCleanupPage', () {
    testWidgets('locks dirty/running/dependent-review items and removes only explicitly selected removable items', (
      tester,
    ) async {
      usePhoneView(tester);
      final backend = _FakeCleanupBackend(
        items: const [
          CollaborationCleanupItem(
            taskId: 'wt-clean',
            title: 'Finished lint pass',
            agent: 'codex',
            status: 'completed',
            cwd: '/repo/.worktrees/wt-clean',
            dirty: false,
            evaluation: 'removable',
            reason: 'Clean finished worktree',
          ),
          CollaborationCleanupItem(
            taskId: 'wt-dirty',
            title: 'Uncommitted refactor',
            agent: 'claude',
            status: 'completed',
            cwd: '/repo/.worktrees/wt-dirty',
            dirty: true,
            evaluation: 'kept-dirty',
            reason: 'Uncommitted changes present',
          ),
          CollaborationCleanupItem(
            taskId: 'wt-running',
            title: 'Active build',
            agent: 'codex',
            status: 'running',
            cwd: '/repo/.worktrees/wt-running',
            dirty: false,
            evaluation: 'kept-running',
            reason: 'Task is still running',
          ),
          CollaborationCleanupItem(
            taskId: 'wt-review',
            title: 'Pending audit source',
            agent: 'claude',
            status: 'completed',
            cwd: '/repo/.worktrees/wt-review',
            dirty: false,
            evaluation: 'kept-dependent-review',
            reason: 'Referenced by pending review task',
          ),
        ],
      );
      final workspaces = _FakeWorkspaces(const [
        Workspace(workspaceId: 'ws-1', title: 'dsh-Go', path: '/repo/dsh-Go', sessionIds: []),
      ]);

      await tester.pumpWidget(
        testApp(const WorkspaceCleanupPage(leadId: 'lead-1'), overrides: _cleanupOverrides(backend, workspaces)),
      );
      await pumpFrames(tester, 10);

      final reviewBtn = tester.widget<FilledButton>(find.byKey(WorkspaceCleanupPage.reviewButtonKey));
      expect(reviewBtn.onPressed, isNull);

      await tester.tap(find.byKey(WorkspaceCleanupPage.worktreeRowKey('wt-dirty')));
      await tester.tap(find.byKey(WorkspaceCleanupPage.worktreeRowKey('wt-running')));
      await tester.tap(find.byKey(WorkspaceCleanupPage.worktreeRowKey('wt-review')));
      await pumpFrames(tester, 4);
      expect(tester.widget<FilledButton>(find.byKey(WorkspaceCleanupPage.reviewButtonKey)).onPressed, isNull);

      await tester.tap(find.byKey(WorkspaceCleanupPage.selectCleanWorktreesKey));
      await pumpFrames(tester, 4);
      expect(tester.widget<FilledButton>(find.byKey(WorkspaceCleanupPage.reviewButtonKey)).onPressed, isNotNull);

      await tester.tap(find.byKey(WorkspaceCleanupPage.reviewButtonKey));
      await pumpFrames(tester, 6);
      expect(find.byKey(WorkspaceCleanupPage.confirmSubmitKey), findsOneWidget);

      await tester.tap(find.byKey(WorkspaceCleanupPage.confirmSubmitKey));
      await pumpFrames(tester, 10);

      expect(backend.executeCalls, hasLength(1));
      expect(backend.executeCalls.single.leadId, 'lead-1');
      expect(backend.executeCalls.single.taskIds, ['wt-clean']);
      expect(backend.executeCalls.single.requestId, isNotEmpty);
      expect(workspaces.removedIds, isEmpty);
    });

    testWidgets('shows honest unsupported notice on legacy host while allowing workspace unregister', (tester) async {
      usePhoneView(tester);
      final backend = _FakeCleanupBackend(items: null);
      final workspaces = _FakeWorkspaces(const [
        Workspace(workspaceId: 'ws-old', title: 'Old repo', path: '/repo/old', sessionIds: []),
      ]);

      await tester.pumpWidget(
        testApp(const WorkspaceCleanupPage(leadId: 'lead-1'), overrides: _cleanupOverrides(backend, workspaces)),
      );
      await pumpFrames(tester, 10);

      expect(find.byKey(WorkspaceCleanupPage.selectCleanWorktreesKey), findsNothing);

      final wsRow = find.byKey(WorkspaceCleanupPage.workspaceRowKey('ws-old'));
      await Scrollable.ensureVisible(tester.element(wsRow), alignment: 0.5);
      await pumpFrames(tester, 4);
      await tester.tap(wsRow);
      await pumpFrames(tester, 4);
      await tester.tap(find.byKey(WorkspaceCleanupPage.reviewButtonKey));
      await pumpFrames(tester, 6);
      await tester.tap(find.byKey(WorkspaceCleanupPage.confirmSubmitKey));
      await pumpFrames(tester, 10);

      expect(workspaces.removedIds, ['ws-old']);
      expect(backend.executeCalls, isEmpty);
    });

    testWidgets(
      'catches worktree execute rejection, keeps selection, shows error, re-previews owner, and skips workspace unregister',
      (tester) async {
        usePhoneView(tester);
        final backend = _FakeCleanupBackend(
          items: const [
            CollaborationCleanupItem(
              taskId: 'wt-clean',
              title: 'Finished lint pass',
              agent: 'codex',
              status: 'completed',
              cwd: '/repo/.worktrees/wt-clean',
              dirty: false,
              evaluation: 'removable',
              reason: 'Clean finished worktree',
            ),
          ],
          executeError: const DshClosedException('Host disconnected mid-cleanup'),
        );
        final workspaces = _FakeWorkspaces(const [
          Workspace(workspaceId: 'ws-1', title: 'dsh-Go', path: '/repo/dsh-Go', sessionIds: []),
        ]);

        await tester.pumpWidget(
          testApp(const WorkspaceCleanupPage(leadId: 'lead-1'), overrides: _cleanupOverrides(backend, workspaces)),
        );
        await pumpFrames(tester, 10);
        final previewsBefore = backend.previewCalls;

        await tester.tap(find.byKey(WorkspaceCleanupPage.worktreeRowKey('wt-clean')));
        final wsRow = find.byKey(WorkspaceCleanupPage.workspaceRowKey('ws-1'));
        await Scrollable.ensureVisible(tester.element(wsRow), alignment: 0.5);
        await pumpFrames(tester, 4);
        await tester.tap(wsRow);
        await pumpFrames(tester, 4);

        await tester.tap(find.byKey(WorkspaceCleanupPage.reviewButtonKey));
        await pumpFrames(tester, 6);
        await tester.tap(find.byKey(WorkspaceCleanupPage.confirmSubmitKey));
        await pumpFrames(tester, 10);

        expect(tester.takeException(), isNull);
        expect(backend.executeCalls, hasLength(1));
        expect(workspaces.removedIds, isEmpty);
        expect(backend.previewCalls, greaterThan(previewsBefore));
        expect(find.textContaining('Host disconnected mid-cleanup'), findsAtLeastNWidgets(1));
        // Both selections stay intact so the user can retry or inspect.
        expect(tester.widget<FilledButton>(find.byKey(WorkspaceCleanupPage.reviewButtonKey)).onPressed, isNotNull);
        expect(
          find.descendant(
            of: find.byKey(WorkspaceCleanupPage.reviewButtonKey),
            matching: find.textContaining('2'),
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'clears stale selection on same-host verified identity switch and fences confirmation and per-workspace unregister',
      (tester) async {
        usePhoneView(tester);
        final backend = _FakeCleanupBackend(
          items: const [
            CollaborationCleanupItem(
              taskId: 'wt-clean',
              title: 'Finished lint pass',
              agent: 'codex',
              status: 'completed',
              cwd: '/repo/.worktrees/wt-clean',
              dirty: false,
              evaluation: 'removable',
              reason: 'Clean finished worktree',
            ),
          ],
        );
        final firstRemove = Completer<void>();
        final workspaces = _FakeWorkspaces(
          const [
            Workspace(workspaceId: 'ws-1', title: 'Repo A', path: '/repo/a', sessionIds: []),
            Workspace(workspaceId: 'ws-2', title: 'Repo B', path: '/repo/b', sessionIds: []),
          ],
          onRemove: (id) async {
            if (id == 'ws-1') await firstRemove.future;
          },
        );
        final identityProvider = NotifierProvider<_SwitchableIdentityCtrl, ReadListIdentity?>(
          () => _SwitchableIdentityCtrl(const ReadListIdentity('local:acct-a')),
        );

        await tester.pumpWidget(
          testApp(
            const WorkspaceCleanupPage(leadId: 'lead-1'),
            overrides: [
              activeHostProvider.overrideWith(() => FixedActiveHost(HostRef.local)),
              activeConnectionProvider.overrideWithValue(const AsyncData(null)),
              readListIdentityProvider.overrideWith((ref) => ref.watch(identityProvider)),
              verifiedHostPreferenceIdentityProvider.overrideWith((ref) => ref.watch(identityProvider)),
              workspaceCleanupBackendProvider.overrideWithValue(backend),
              workspacesProvider.overrideWith(() => workspaces),
              agentConversationCatalogProvider.overrideWith((_) async => const [AgentConversationAgent(id: 'dsh')]),
            ],
          ),
        );
        await pumpFrames(tester, 10);
        final container = ProviderScope.containerOf(tester.element(find.byType(WorkspaceCleanupPage)), listen: false);

        // 1. Account switch while confirmation dialog is open aborts without executing or unregistering.
        await tester.tap(find.byKey(WorkspaceCleanupPage.worktreeRowKey('wt-clean')));
        await pumpFrames(tester, 4);
        await tester.tap(find.byKey(WorkspaceCleanupPage.reviewButtonKey));
        await pumpFrames(tester, 6);
        container.read(identityProvider.notifier).set(const ReadListIdentity('local:acct-b'));
        await pumpFrames(tester, 4);
        await tester.tap(find.byKey(WorkspaceCleanupPage.confirmSubmitKey));
        await pumpFrames(tester, 10);
        expect(backend.executeCalls, isEmpty);
        expect(workspaces.removedIds, isEmpty);
        expect(tester.widget<FilledButton>(find.byKey(WorkspaceCleanupPage.reviewButtonKey)).onPressed, isNull);

        // 2. Account switch mid-unregister stops before removing the second workspace.
        for (final id in const ['ws-1', 'ws-2']) {
          final row = find.byKey(WorkspaceCleanupPage.workspaceRowKey(id));
          await Scrollable.ensureVisible(tester.element(row), alignment: 0.5);
          await pumpFrames(tester, 4);
          await tester.tap(row);
          await pumpFrames(tester, 4);
        }
        await tester.tap(find.byKey(WorkspaceCleanupPage.reviewButtonKey));
        await pumpFrames(tester, 6);
        await tester.tap(find.byKey(WorkspaceCleanupPage.confirmSubmitKey));
        await pumpFrames(tester, 4);

        container.read(identityProvider.notifier).set(const ReadListIdentity('local:acct-c'));
        firstRemove.complete();
        await pumpFrames(tester, 10);

        expect(workspaces.removedIds, ['ws-1']);
        expect(tester.widget<FilledButton>(find.byKey(WorkspaceCleanupPage.reviewButtonKey)).onPressed, isNull);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('GitHubWorkspaceRef strict validation & GitHubWorkPage fencing', () {
    test('accepts strictly https://github.com/<owner>/<repo>/(issues|pull)/<number>', () {
      final issue = GitHubWorkspaceRef.tryParse('https://github.com/ccch1mneyyy/dsh-Go/issues/42');
      expect(issue, isNotNull);
      expect(issue!.owner, 'ccch1mneyyy');
      expect(issue.repo, 'dsh-Go');
      expect(issue.kind, 'issues');
      expect(issue.number, 42);
      expect(issue.isPullRequest, isFalse);
      expect(issue.canonicalUrl, 'https://github.com/ccch1mneyyy/dsh-Go/issues/42');

      final pr = GitHubWorkspaceRef.tryParse('  https://github.com/org-1/repo.name/pull/108/  ');
      expect(pr, isNotNull);
      expect(pr!.isPullRequest, isTrue);
      expect(pr.label, 'org-1/repo.name#108');

      for (final bad in const [
        'http://github.com/a/b/issues/1',
        'https://evil.example.com/a/b/issues/1',
        'https://github.com/a/b/issues/0',
        'https://github.com/a/b/issues/-5',
        'https://github.com/a/b/issues/12/comments',
        'https://github.com/a/b/issues/12?token=abc',
        'https://github.com/a/b/issues/12#issuecomment-1',
        'https://github.com/a/b/commits/12',
        'https://github.com/../b/pull/1',
        'gh pr view 12',
      ]) {
        expect(GitHubWorkspaceRef.tryParse(bad), isNull, reason: 'Expected rejection for: $bad');
      }
    });

    testWidgets('refuses storage fallback to host id when verified identity is absent', (tester) async {
      usePhoneView(tester);
      // Even if a legacy key using host id existed, unverified identity MUST NOT read or write it.
      await SharedPreferencesAsync().setString(
        'githubWorkspaceRefs.v1.local.local',
        jsonEncode({'ws-1': ['https://github.com/ccch1mneyyy/dsh-Go/issues/1']}),
      );
      final workspaces = _FakeWorkspaces(const [
        Workspace(workspaceId: 'ws-1', title: 'dsh-Go', path: '/repo/dsh-Go', sessionIds: []),
      ]);

      await tester.pumpWidget(
        testApp(
          const GitHubWorkPage(
            initialWorkspace: Workspace(workspaceId: 'ws-1', title: 'dsh-Go', path: '/repo/dsh-Go', sessionIds: []),
          ),
          overrides: [
            activeHostProvider.overrideWith(() => FixedActiveHost(HostRef.local)),
            activeConnectionProvider.overrideWithValue(const AsyncData(null)),
            readListIdentityProvider.overrideWithValue(null),
            verifiedHostPreferenceIdentityProvider.overrideWithValue(null),
            workspacesProvider.overrideWith(() => workspaces),
            agentConversationCatalogProvider.overrideWith((_) async => const [AgentConversationAgent(id: 'dsh')]),
          ],
        ),
      );
      await pumpFrames(tester, 10);

      expect(find.byKey(GitHubWorkPage.refRowKey('https://github.com/ccch1mneyyy/dsh-Go/issues/1')), findsNothing);
      expect(find.text('连接并确认当前主机后，才能添加或移除 GitHub 引用。'), findsOneWidget);

      // Tapping disabled add button does not open prompt.
      await tester.tap(find.byKey(GitHubWorkPage.addRefButtonKey));
      await pumpFrames(tester, 6);
      expect(find.byType(TextField), findsNothing);
    });

    test('serializes add/remove against initial preference hydration without clobbering stored refs', () async {
      const identity = ReadListIdentity('host-a-verified');
      final existing = GitHubWorkspaceRef.tryParse('https://github.com/ccch1mneyyy/dsh-Go/issues/10')!;
      final added = GitHubWorkspaceRef.tryParse('https://github.com/ccch1mneyyy/dsh-Go/pull/20')!;
      await SharedPreferencesAsync().setString(
        'githubWorkspaceRefs.v1.${identity.digest}',
        jsonEncode({'ws-1': [existing.canonicalUrl]}),
      );

      final container = ProviderContainer(
        overrides: [
          verifiedHostPreferenceIdentityProvider.overrideWithValue(identity),
        ],
      );
      addTearDown(container.dispose);

      // Immediately trigger add BEFORE hydration completes.
      container.read(githubWorkspaceRefsProvider);
      final ok = await container.read(githubWorkspaceRefsProvider.notifier).add(
        'ws-1',
        added,
        expectedIdentity: identity,
      );
      expect(ok, isTrue);
      // Let any queued hydration settle too.
      await Future<void>.delayed(Duration.zero);

      final refs = container.read(githubWorkspaceRefsProvider)['ws-1'];
      expect(refs, containsAll([existing, added]));
    });

    testWidgets('reuses AgentLaunchSheet chooser for GitHub ref dispatch and fences add/remove/actions on identity change with zero clipboard or provider traffic', (
      tester,
    ) async {
      usePhoneView(tester);
      const idA = ReadListIdentity('host-a-id');
      const idB = ReadListIdentity('host-b-id');
      const ws1 = Workspace(workspaceId: 'ws-1', title: 'dsh-Go', path: '/repo/dsh-Go', sessionIds: []);
      final workspaces = _FakeWorkspaces(const [ws1]);
      final openedUrls = <Uri>[];
      var clipboardWrites = 0;
      var catalogCalls = 0;
      final collabBackend = FakeCollaborationBackend();

      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') clipboardWrites++;
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

      await tester.pumpWidget(
        testApp(
          const GitHubWorkPage(initialWorkspace: ws1, leadSessionId: 'lead-a'),
          overrides: [
            activeHostProvider.overrideWith(_SwitchableHostCtrl.new),
            _testIdentityProvider.overrideWith(() => _SwitchableIdentityCtrl(idA)),
            readListIdentityProvider.overrideWith((ref) => ref.watch(_testIdentityProvider)),
            verifiedHostPreferenceIdentityProvider.overrideWith((ref) => ref.watch(_testIdentityProvider)),
            activeConnectionProvider.overrideWithValue(const AsyncData(null)),
            workspacesProvider.overrideWith(() => workspaces),
            collaborationBackendProvider.overrideWithValue(collabBackend),
            starLinkOpenerProvider.overrideWithValue((uri) async {
              openedUrls.add(uri);
              return false; // would fall back to clipboard if ever called
            }),
            agentConversationCatalogProvider.overrideWith((ref) async {
              catalogCalls++;
              return const [
                AgentConversationAgent(id: 'dsh', chat: true, cli: false),
                AgentConversationAgent(
                  id: 'claude',
                  models: ['claude-sonnet-4-6'],
                  model: 'claude-sonnet-4-6',
                  chat: true,
                  cli: true,
                ),
              ];
            }),
          ],
        ),
      );
      await pumpFrames(tester, 10);
      final container = ProviderScope.containerOf(tester.element(find.byType(GitHubWorkPage)), listen: false);

      // 1. Add validated PR ref on host A.
      await tester.tap(find.byKey(GitHubWorkPage.addRefButtonKey));
      await pumpFrames(tester, 6);
      await tester.enterText(find.byType(TextField).first, 'https://github.com/ccch1mneyyy/dsh-Go/pull/77');
      await pumpFrames(tester, 4);
      await tester.tap(find.byType(FilledButton).last);
      await pumpFrames(tester, 8);

      final refRow = find.byKey(GitHubWorkPage.refRowKey('https://github.com/ccch1mneyyy/dsh-Go/pull/77'));
      expect(refRow, findsOneWidget);
      expect(find.text('ccch1mneyyy/dsh-Go#77'), findsOneWidget);

      // 2. Dispatch reuses AgentLaunchSheet chooser; picking Claude creates draft with GitHub ref & workspace.
      await tester.tap(refRow);
      await pumpFrames(tester, 6);
      await tester.tap(find.text('派发给智能体处理'));
      await pumpFrames(tester, 8);

      expect(find.byKey(AgentLaunchSheet.sheetKey), findsOneWidget);
      await tester.tap(find.byKey(AgentLaunchSheet.agentTileKey('claude')));
      await pumpFrames(tester, 8);

      final tabA = container.read(agentWorkbenchProvider).activeTab;
      expect(tabA, isNotNull);
      expect(tabA!.agent, 'claude');
      expect(tabA.cwd, '/repo/dsh-Go');
      expect(tabA.draft, contains('https://github.com/ccch1mneyyy/dsh-Go/pull/77'));

      // 3. Fence action sheet against identity change BEFORE retiring host A's leadSessionId:
      // Open action sheet on host A (with leadSessionId='lead-a'), switch identity to idB, tap Send to Lead -> NO collaboration traffic.
      await tester.tap(refRow);
      await pumpFrames(tester, 6);
      container.read(_testIdentityProvider.notifier).set(idB);
      await pumpFrames(tester, 6);
      await tester.tap(find.text('交给当前 Lead 协作'));
      await pumpFrames(tester, 8);
      expect(collabBackend.sentLeadGoals, isEmpty);
      expect(collabBackend.boardCalls, isEmpty);

      // Restore idA, open action sheet, switch host to host B + idB, tap Open on GitHub -> NO URL, NO clipboard!
      container.read(_testIdentityProvider.notifier).set(idA);
      await pumpFrames(tester, 8);
      final catalogCallsBeforeFence = catalogCalls;
      await tester.tap(refRow);
      await pumpFrames(tester, 6);
      container.read(activeHostProvider.notifier).select(const HostRef.ssh('host-b'));
      container.read(_testIdentityProvider.notifier).set(idB);
      await pumpFrames(tester, 6);
      await tester.tap(find.text('在 GitHub 打开'));
      await pumpFrames(tester, 8);
      expect(openedUrls, isEmpty);
      expect(clipboardWrites, 0);
      expect(container.read(agentWorkbenchProvider).activeTab, isNull);
      expect(catalogCalls, catalogCallsBeforeFence);

      // Switch back to host A: ref still exists, test fencing 'dispatch' and 'remove' on identity change.
      container.read(activeHostProvider.notifier).select(HostRef.local);
      container.read(_testIdentityProvider.notifier).set(idA);
      await pumpFrames(tester, 8);
      expect(refRow, findsOneWidget);

      // Open action sheet on host A, switch identity to idB, tap Dispatch -> chooser NEVER opens, NO draft, NO provider traffic.
      final callsBeforeDispatchFence = catalogCalls;
      await tester.tap(refRow);
      await pumpFrames(tester, 6);
      container.read(_testIdentityProvider.notifier).set(idB);
      await pumpFrames(tester, 6);
      await tester.tap(find.text('派发给智能体处理'));
      await pumpFrames(tester, 8);
      expect(find.byKey(AgentLaunchSheet.sheetKey), findsNothing);
      expect(container.read(agentWorkbenchProvider).tabs, isEmpty);
      expect(catalogCalls, callsBeforeDispatchFence);

      // Open action sheet on host A, switch identity to idB, tap Delete -> host A ref MUST remain intact.
      container.read(_testIdentityProvider.notifier).set(idA);
      await pumpFrames(tester, 8);
      await tester.tap(refRow);
      await pumpFrames(tester, 6);
      container.read(_testIdentityProvider.notifier).set(idB);
      await pumpFrames(tester, 6);
      await tester.tap(find.text('删除'));
      await pumpFrames(tester, 8);
      container.read(_testIdentityProvider.notifier).set(idA);
      await pumpFrames(tester, 8);
      expect(refRow, findsOneWidget);

      // Open chooser via Dispatch on host A, switch to host B while chooser is open, tap DSH on host B ->
      // old-host GitHub draft MUST NOT leak onto host B's new draft.
      await tester.tap(refRow);
      await pumpFrames(tester, 6);
      await tester.tap(find.text('派发给智能体处理'));
      await pumpFrames(tester, 8);
      expect(find.byKey(AgentLaunchSheet.sheetKey), findsOneWidget);
      container.read(activeHostProvider.notifier).select(const HostRef.ssh('host-b'));
      container.read(_testIdentityProvider.notifier).set(idB);
      await pumpFrames(tester, 8);
      await tester.tap(find.byKey(AgentLaunchSheet.agentTileKey('dsh')));
      await pumpFrames(tester, 8);
      expect(container.read(agentWorkbenchProvider).activeTab?.draft ?? '', isEmpty);

      // Switch back to host A, open Add dialog, switch identity to idB, submit -> MUST NOT write to idB.
      container.read(activeHostProvider.notifier).select(HostRef.local);
      container.read(_testIdentityProvider.notifier).set(idA);
      await pumpFrames(tester, 8);
      await tester.tap(find.byKey(GitHubWorkPage.addRefButtonKey));
      await pumpFrames(tester, 6);
      await tester.enterText(find.byType(TextField).first, 'https://github.com/ccch1mneyyy/dsh-Go/issues/99');
      await pumpFrames(tester, 4);
      container.read(_testIdentityProvider.notifier).set(idB);
      await pumpFrames(tester, 4);
      await tester.tap(find.byType(FilledButton).last);
      await pumpFrames(tester, 8);
      expect(container.read(githubWorkspaceRefsProvider), isEmpty);
      expect(await SharedPreferencesAsync().getString('githubWorkspaceRefs.v1.${idB.digest}'), isNull);
    });
  });
}
