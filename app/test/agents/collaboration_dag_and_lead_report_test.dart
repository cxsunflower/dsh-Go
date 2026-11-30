// Unit and widget tests for:
// * Topological DAG stage computation (`computeCollaborationDagStages`)
// * `CollaborationBoardView` Status List <-> DAG Flow switching & inline detail transcript
// * `CollaborationResultCard` strictly reading `sourceRaw` metadata (never reconstructing
//   IDs from message text), expanding inline provider transcripts, and navigating to
//   `CollaborationMemberPage` / `TeamPage(initialCollab: true)`

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/collaboration_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/ui/agents/collaboration_board.dart';
import 'package:dsh_app/ui/agents/collaboration_member_page.dart';
import 'package:dsh_app/ui/agents/team_page.dart';
import 'package:dsh_app/ui/chat/secret_mask.dart';
import 'package:dsh_app/ui/chat/widgets/collaboration_result_card.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart' show loadTestFonts, pumpFrames, testApp, usePhoneView;
import 'collaboration_acceptance_support.dart';

List<String> _captureClipboard(WidgetTester tester) {
  final copied = <String>[];
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') {
      copied.add((call.arguments as Map)['text'] as String);
    }
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
  return copied;
}

void main() {
  setUpAll(() async {
    await loadTestFonts();
  });
  tearDown(() => AppLocale.use(AppLocale.zhCN));

  group('computeCollaborationDagStages', () {
    test('groups independent roots, fan-in dependencies, and sourceTaskId edges topologically', () {
      const t1 = CollaborationTask(id: 't1', title: 'Research', description: '', agent: 'claude', status: 'completed');
      const t2 = CollaborationTask(id: 't2', title: 'Implement', description: '', agent: 'codex', status: 'running', blockedBy: ['t1']);
      const t3 = CollaborationTask(
        id: 't3',
        title: 'Review',
        description: '',
        agent: 'antigravity',
        status: 'pending',
        blockedBy: ['t2'],
        sourceTaskId: 't2',
      );
      const t4 = CollaborationTask(id: 't4', title: 'Parallel docs', description: '', agent: 'dsh', status: 'completed');

      final stages = computeCollaborationDagStages(const [t3, t2, t1, t4]);
      expect(stages.length, 3);
      expect(stages[0].map((t) => t.id), ['t1', 't4']);
      expect(stages[1].map((t) => t.id), ['t2']);
      expect(stages[2].map((t) => t.id), ['t3']);
    });

    test('handles cycles gracefully without infinite loop', () {
      const a = CollaborationTask(id: 'a', title: 'A', description: '', agent: 'claude', status: 'pending', blockedBy: ['b']);
      const b = CollaborationTask(id: 'b', title: 'B', description: '', agent: 'codex', status: 'pending', blockedBy: ['a']);

      final stages = computeCollaborationDagStages(const [a, b]);
      expect(stages.expand((s) => s).map((t) => t.id).toSet(), {'a', 'b'});
    });

    test('computeVisibleCollaborationDagStages preserves original stage numbers across filtered cross-agent chains', () {
      const t1 = CollaborationTask(id: 't1', title: 'Build API', description: '', agent: 'codex', status: 'completed');
      const t2 = CollaborationTask(
        id: 't2',
        title: 'Audit API',
        description: '',
        agent: 'claude',
        status: 'running',
        blockedBy: ['t1'],
      );
      const t3 = CollaborationTask(
        id: 't3',
        title: 'Verify rollout',
        description: '',
        agent: 'antigravity',
        status: 'pending',
        sourceTaskId: 't2',
      );
      const t4 = CollaborationTask(
        id: 't4',
        title: 'Finalize patch',
        description: '',
        agent: 'codex',
        status: 'pending',
        blockedBy: ['t2'],
      );
      const all = [t1, t2, t3, t4];

      final laterOnly = computeVisibleCollaborationDagStages(all, const [t3]);
      expect(laterOnly.length, 1);
      expect(laterOnly.single.stageNumber, 3);
      expect(laterOnly.single.tasks.map((t) => t.id), ['t3']);

      final codexOnly = computeVisibleCollaborationDagStages(all, const [t1, t4]);
      expect(codexOnly.map((s) => s.stageNumber), [1, 3]);
      expect(codexOnly[0].tasks.map((t) => t.id), ['t1']);
      expect(codexOnly[1].tasks.map((t) => t.id), ['t4']);
    });
  });

  group('CollaborationBoardView DAG mode', () {
    testWidgets('switches between Status List and DAG Flow and renders stages & dependencies', (tester) async {
      usePhoneView(tester);
      CollaborationTranscriptController.pollInterval = Duration.zero;
      addTearDown(() => CollaborationTranscriptController.pollInterval = const Duration(seconds: 2));

      final backend = FakeCollaborationBackend(
        board: const CollaborationBoard(
          agents: ['dsh', 'claude', 'codex'],
          tasks: [
            CollaborationTask(id: 't-1', title: 'Build API', description: 'Build bridge', agent: 'codex', status: 'completed'),
            CollaborationTask(
              id: 't-2',
              title: 'Audit API',
              description: 'Review bridge',
              agent: 'claude',
              status: 'pending',
              blockedBy: ['t-1'],
              sourceTaskId: 't-1',
            ),
          ],
        ),
      );

      await tester.pumpWidget(
        testApp(
          const Scaffold(body: CollaborationBoardView(leadId: 'lead-1')),
          overrides: [collaborationBackendProvider.overrideWithValue(backend)],
        ),
      );
      await pumpFrames(tester, 10);

      // Default is list view; switch to DAG flow via SegmentedPill.
      expect(find.byKey(CollaborationBoardView.viewModeSwitcherKey), findsOneWidget);
      await tester.tap(find.text('依赖编排'));
      await pumpFrames(tester, 6);

      expect(find.byKey(CollaborationBoardView.dagContainerKey), findsOneWidget);
      expect(find.byKey(CollaborationBoardView.dagNodeKey('t-1')), findsOneWidget);
      expect(find.byKey(CollaborationBoardView.dagNodeKey('t-2')), findsOneWidget);
    });

    testWidgets('filtering a cross-agent DAG retains original stage numbers, hidden dep names, visible counts, and list view', (
      tester,
    ) async {
      usePhoneView(tester);
      CollaborationTranscriptController.pollInterval = Duration.zero;
      addTearDown(() => CollaborationTranscriptController.pollInterval = const Duration(seconds: 2));

      final backend = FakeCollaborationBackend(
        board: const CollaborationBoard(
          agents: ['dsh', 'codex', 'claude', 'antigravity'],
          tasks: [
            CollaborationTask(
              id: 't-1',
              title: 'Build API',
              description: 'Implement endpoints',
              agent: 'codex',
              status: 'completed',
            ),
            CollaborationTask(
              id: 't-2',
              title: 'Audit API',
              description: 'Security review',
              agent: 'claude',
              status: 'running',
              blockedBy: ['t-1'],
            ),
            CollaborationTask(
              id: 't-3',
              title: 'Verify rollout',
              description: 'Smoke test worktree',
              agent: 'antigravity',
              status: 'pending',
              sourceTaskId: 't-2',
            ),
            CollaborationTask(
              id: 't-4',
              title: 'Finalize patch',
              description: 'Apply audit fixes',
              agent: 'codex',
              status: 'pending',
              blockedBy: ['t-2'],
            ),
          ],
        ),
      );

      await tester.pumpWidget(
        testApp(
          const Scaffold(
            body: SingleChildScrollView(child: CollaborationBoardView(leadId: 'lead-1')),
          ),
          overrides: [collaborationBackendProvider.overrideWithValue(backend)],
        ),
      );
      await pumpFrames(tester, 10);

      // Switch to DAG flow: unfiltered cross-agent chain has stages 1 -> 2 -> 3.
      await tester.tap(find.text('依赖编排'));
      await pumpFrames(tester, 6);

      expect(find.byKey(CollaborationBoardView.dagStageKey(1)), findsOneWidget);
      expect(find.byKey(CollaborationBoardView.dagStageKey(2)), findsOneWidget);
      expect(find.byKey(CollaborationBoardView.dagStageKey(3)), findsOneWidget);
      expect(find.descendant(of: find.byKey(CollaborationBoardView.dagStageKey(3)), matching: find.text('2')), findsOneWidget);

      // Filter to a later-stage agent (antigravity -> Stage 3 only).
      await tester.tap(find.byKey(CollaborationBoardView.agentFilterKey('antigravity')));
      await pumpFrames(tester, 6);

      // Original Stage 3 is kept; no empty Stage 1/2 groups; no misleading root label.
      expect(find.byKey(CollaborationBoardView.dagStageKey(1)), findsNothing);
      expect(find.byKey(CollaborationBoardView.dagStageKey(2)), findsNothing);
      final stage3Header = find.byKey(CollaborationBoardView.dagStageKey(3));
      expect(stage3Header, findsOneWidget);
      expect(find.descendant(of: stage3Header, matching: find.text('阶段 3')), findsOneWidget);
      expect(find.descendant(of: stage3Header, matching: find.text('1')), findsOneWidget);
      expect(find.text('起点任务'), findsNothing);

      // Visible card keeps hidden upstream dependency task name from the full graph.
      expect(find.byKey(CollaborationBoardView.dagNodeKey('t-3')), findsOneWidget);
      expect(find.byKey(CollaborationBoardView.dagNodeKey('t-1')), findsNothing);
      expect(find.byKey(CollaborationBoardView.dagNodeKey('t-2')), findsNothing);
      expect(find.text('← Audit API'), findsOneWidget);

      // Filter to codex (Stage 1 + Stage 3, with Stage 2 hidden).
      await tester.tap(find.byKey(CollaborationBoardView.agentFilterKey('codex')));
      await pumpFrames(tester, 6);

      final stage1Header = find.byKey(CollaborationBoardView.dagStageKey(1));
      expect(stage1Header, findsOneWidget);
      expect(find.descendant(of: stage1Header, matching: find.text('阶段 1')), findsOneWidget);
      expect(find.descendant(of: stage1Header, matching: find.text('1')), findsOneWidget);
      expect(find.byKey(CollaborationBoardView.dagStageKey(2)), findsNothing);
      expect(find.byKey(CollaborationBoardView.dagStageKey(3)), findsOneWidget);
      expect(find.descendant(of: find.byKey(CollaborationBoardView.dagStageKey(3)), matching: find.text('1')), findsOneWidget);
      expect(find.text('起点任务'), findsNothing);
      expect(find.byKey(CollaborationBoardView.dagNodeKey('t-1')), findsOneWidget);
      expect(find.byKey(CollaborationBoardView.dagNodeKey('t-4')), findsOneWidget);
      expect(find.text('← Audit API'), findsOneWidget);

      // Switch back to Status List: filtered list view and visible counts stay intact.
      await tester.tap(find.text('状态列表'));
      await pumpFrames(tester, 6);

      expect(find.byKey(CollaborationBoardView.dagContainerKey), findsNothing);
      expect(find.text('已完成 · 1'), findsOneWidget);
      expect(find.text('待开始 · 1'), findsOneWidget);
      expect(find.text('运行中 · 1'), findsNothing);
      expect(find.byKey(CollaborationBoardView.taskRowKey('t-1')), findsOneWidget);
      expect(find.byKey(CollaborationBoardView.taskRowKey('t-4')), findsOneWidget);
      expect(find.byKey(CollaborationBoardView.taskRowKey('t-2')), findsNothing);
      expect(find.byKey(CollaborationBoardView.taskRowKey('t-3')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('default Status List and DAG render cleanly at 274dp and 320dp with 1.5x font scale and long status/agent', (
      tester,
    ) async {
      CollaborationTranscriptController.pollInterval = Duration.zero;
      addTearDown(() => CollaborationTranscriptController.pollInterval = const Duration(seconds: 2));

      final semantics = tester.ensureSemantics();
      try {
        for (final (width, locale, completedLabel, dagLabel) in const [
          (274.0, AppLocale.en, 'Completed', 'DAG flow'),
          (274.0, AppLocale.zhCN, '已完成', '依赖编排'),
          (320.0, AppLocale.en, 'Completed', 'DAG flow'),
        ]) {
          AppLocale.use(locale);
          tester.view.devicePixelRatio = 2;
          tester.view.physicalSize = Size(width * 2, 820 * 2);
          addTearDown(tester.view.reset);

          final backend = FakeCollaborationBackend(
            board: const CollaborationBoard(
              agents: ['antigravity', 'claude', 'gemini-cli'],
              tasks: [
                CollaborationTask(
                  id: 't-long-1',
                  title: 'Verify narrow responsive status list layout with multi-line title wrapping cleanly',
                  description: 'Check 274dp font_scale 1.5 status row',
                  agent: 'antigravity',
                  status: 'completed',
                  write: false,
                  sourceTaskId: 'task-upstream-001',
                  result: 'All narrow-width responsive assertions and multi-line notes stay readable.',
                ),
                CollaborationTask(
                  id: 't-long-2',
                  title: 'Audit downstream handoff with long custom status and blocked dependency text',
                  description: 'Verify custom status chip and details button',
                  agent: 'claude',
                  status: 'waiting_for_external_review',
                  write: true,
                  blockedBy: ['t-long-1'],
                  error: 'Upstream approval pending before merge.',
                ),
              ],
            ),
          );

          final overflowErrors = <FlutterErrorDetails>[];
          final originalOnError = FlutterError.onError;
          FlutterError.onError = (details) {
            overflowErrors.add(details);
            originalOnError?.call(details);
          };
          try {
            await tester.pumpWidget(
              testApp(
                MediaQuery(
                  data: MediaQueryData(size: Size(width, 820), textScaler: const TextScaler.linear(1.5)),
                  child: Scaffold(
                    body: SingleChildScrollView(
                      child: CollaborationBoardView(
                        key: ValueKey<String>('board-$width-${locale.languageCode}'),
                        leadId: 'lead-narrow',
                      ),
                    ),
                  ),
                ),
                overrides: [collaborationBackendProvider.overrideWithValue(backend)],
              ),
            );
            await pumpFrames(tester, 10);

            expect(overflowErrors, isEmpty);
            expect(tester.takeException(), isNull);

            // Default view is Status List; both rows render all content, status semantics, and action buttons.
            final row1 = find.byKey(CollaborationBoardView.taskRowKey('t-long-1'));
            final row2 = find.byKey(CollaborationBoardView.taskRowKey('t-long-2'));
            expect(row1, findsOneWidget);
            expect(row2, findsOneWidget);

            expect(find.descendant(of: row1, matching: find.text(completedLabel)), findsOneWidget);
            expect(find.descendant(of: row1, matching: find.text('Antigravity')), findsOneWidget);
            expect(
              find.descendant(of: row1, matching: find.textContaining('task-upstream-001')),
              findsOneWidget,
            );
            expect(
              find.descendant(
                of: row1,
                matching: find.textContaining('All narrow-width responsive assertions'),
              ),
              findsOneWidget,
            );
            expect(find.bySemanticsLabel(completedLabel), findsWidgets);

            expect(find.descendant(of: row2, matching: find.text('waiting_for_external_review')), findsOneWidget);
            expect(find.descendant(of: row2, matching: find.text('Claude Code')), findsOneWidget);
            expect(find.descendant(of: row2, matching: find.textContaining('t-long-1')), findsOneWidget);
            expect(
              find.descendant(of: row2, matching: find.textContaining('Upstream approval pending')),
              findsOneWidget,
            );
            expect(find.bySemanticsLabel('waiting_for_external_review'), findsOneWidget);

            // Action button remains accessible and tappable at 274dp / 320dp 1.5x.
            final actionBtn = find.byKey(CollaborationBoardView.taskActionKey('t-long-1'));
            expect(actionBtn, findsOneWidget);
            final actionSemantics = tester.getSemantics(actionBtn).getSemanticsData();
            expect(actionSemantics.flagsCollection.isButton, isTrue);
            expect(actionSemantics.hasAction(SemanticsAction.tap), isTrue);

            // Switch to DAG mode at the same narrow width + 1.5x font scale.
            await tester.ensureVisible(find.text(dagLabel));
            await tester.tap(find.text(dagLabel));
            await pumpFrames(tester, 8);
            expect(find.byKey(CollaborationBoardView.dagContainerKey), findsOneWidget);
            expect(find.byKey(CollaborationBoardView.dagNodeKey('t-long-1')), findsOneWidget);
            expect(find.byKey(CollaborationBoardView.dagNodeKey('t-long-2')), findsOneWidget);
            expect(overflowErrors, isEmpty);
            expect(tester.takeException(), isNull);
          } finally {
            FlutterError.onError = originalOnError;
          }
        }
      } finally {
        semantics.dispose();
      }
    });
  });

  group('CollaborationResultCard', () {
    test('CollaborationNoticeMeta reads strictly from sourceRaw and never parses content text or defaults missing status to completed', () {
      final emptyMeta = CollaborationNoticeMeta.fromSourceRaw(const {});
      expect(emptyMeta.taskId, isNull);
      expect(emptyMeta.leadId, isNull);
      expect(emptyMeta.agentId, 'dsh');
      expect(emptyMeta.status, 'unknown');

      final legacyMeta = CollaborationNoticeMeta.fromSourceRaw(const {
        'kind': 'dsh-go-collaboration',
        'taskId': 'task-old',
        'agent': 'claude',
        'status': 'unexpected-status',
      });
      expect(legacyMeta.status, 'unknown');

      final populated = CollaborationNoticeMeta.fromSourceRaw(const {
        'kind': 'dsh-go-collaboration',
        'form': 'notice',
        'leadId': 'lead-99',
        'taskId': 'task-42',
        'agent': 'claude',
        'status': 'completed',
        'summary': 'Auth audit passed',
      });
      expect(populated.leadId, 'lead-99');
      expect(populated.taskId, 'task-42');
      expect(populated.agentId, 'claude');
      expect(populated.status, 'completed');
      expect(populated.summary, 'Auth audit passed');
    });

    testWidgets('expands inline provider transcript and opens task / board using sourceRaw IDs', (tester) async {
      usePhoneView(tester);
      CollaborationTranscriptController.pollInterval = Duration.zero;
      addTearDown(() => CollaborationTranscriptController.pollInterval = const Duration(seconds: 2));

      final backend = FakeCollaborationBackend(
        board: const CollaborationBoard(
          agents: ['dsh', 'claude'],
          tasks: [
            CollaborationTask(
              id: 'task-42',
              title: 'Security review',
              description: 'Check endpoints',
              agent: 'claude',
              status: 'completed',
              result: 'All checks passed.',
            ),
          ],
        ),
        transcripts: {
          'task-42': const [
            CollaborationItem(
              id: 'item-1',
              kind: 'message',
              title: 'Claude',
              text: 'Verified cleanup endpoint enforces selected-only removal.',
            ),
          ],
        },
      );

      await tester.pumpWidget(
        testApp(
          const Scaffold(
            body: SingleChildScrollView(
              padding: EdgeInsets.all(16),
              child: CollaborationResultCard(
                sessionId: 'lead-1',
                text: 'Task finished without errors. (Ignore fake id task-999 in text)',
                sourceRaw: {
                  'kind': 'dsh-go-collaboration',
                  'form': 'notice',
                  'leadId': 'lead-1',
                  'taskId': 'task-42',
                  'agent': 'claude',
                  'status': 'completed',
                  'summary': 'Security review',
                },
              ),
            ),
          ),
          overrides: [collaborationBackendProvider.overrideWithValue(backend)],
        ),
      );
      await pumpFrames(tester, 8);

      expect(find.byKey(CollaborationResultCard.cardKey('task-42')), findsOneWidget);
      expect(find.text('Security review'), findsOneWidget);

      // Expand inline transcript preview using sourceRaw taskId='task-42' (never text's 'task-999').
      await tester.tap(find.byKey(CollaborationResultCard.toggleTranscriptKey('task-42')));
      await pumpFrames(tester, 10);

      expect(backend.transcriptCalls, [(leadId: 'lead-1', taskId: 'task-42')]);
      expect(find.textContaining('Verified cleanup endpoint enforces selected-only removal.'), findsOneWidget);

      // Tap Open Task -> pushes CollaborationMemberPage for task-42.
      await tester.tap(find.byKey(CollaborationResultCard.openTaskKey('task-42')));
      await pumpFrames(tester, 10);
      expect(find.byType(CollaborationMemberPage), findsOneWidget);

      // Pop back and tap Open Board -> pushes TeamPage(initialCollab: true).
      Navigator.of(tester.element(find.byType(CollaborationMemberPage))).pop();
      await pumpFrames(tester, 8);
      await tester.tap(find.byKey(CollaborationResultCard.openBoardKey));
      await pumpFrames(tester, 10);
      final teamPage = tester.widget<TeamPage>(find.byType(TeamPage));
      expect(teamPage.initialCollab, isTrue);
    });

    testWidgets('hides task-specific actions when sourceRaw omits taskId', (tester) async {
      usePhoneView(tester);

      await tester.pumpWidget(
        testApp(
          const Scaffold(
            body: CollaborationResultCard(
              sessionId: 'lead-1',
              text: 'taskId=fake-from-text-only',
              sourceRaw: {'kind': 'dsh-go-collaboration', 'status': 'completed'},
            ),
          ),
        ),
      );
      await pumpFrames(tester, 6);

      expect(find.byKey(CollaborationResultCard.openTaskKey('fake-from-text-only')), findsNothing);
      expect(find.byKey(CollaborationResultCard.toggleTranscriptKey('fake-from-text-only')), findsNothing);
      expect(find.byKey(CollaborationResultCard.openBoardKey), findsOneWidget);
    });

    testWidgets('missing or legacy status shows unknown (not completed or pending) in both inline card and opened task route', (
      tester,
    ) async {
      usePhoneView(tester);
      CollaborationTranscriptController.pollInterval = Duration.zero;
      addTearDown(() => CollaborationTranscriptController.pollInterval = const Duration(seconds: 2));

      final backend = FakeCollaborationBackend(
        board: const CollaborationBoard(agents: ['dsh', 'claude'], tasks: []),
      );

      await tester.pumpWidget(
        testApp(
          const Scaffold(
            body: SingleChildScrollView(
              padding: EdgeInsets.all(16),
              child: CollaborationResultCard(
                sessionId: 'lead-1',
                text: 'Older host notice body without status field.',
                sourceRaw: {
                  'kind': 'dsh-go-collaboration',
                  'leadId': 'lead-1',
                  'taskId': 'task-legacy',
                  'agent': 'claude',
                  'summary': 'Legacy audit',
                },
              ),
            ),
          ),
          overrides: [collaborationBackendProvider.overrideWithValue(backend)],
        ),
      );
      await pumpFrames(tester, 8);

      // Inline preview MUST show Unknown ('未知'), never Completed ('已完成') or Pending ('待开始').
      expect(find.text('未知'), findsOneWidget);
      expect(find.text('已完成'), findsNothing);
      expect(find.text('待开始'), findsNothing);

      // Opening the task route pushes CollaborationMemberPage which MUST ALSO distinguish Unknown
      // (never green Result or false Completed/Pending).
      await tester.tap(find.byKey(CollaborationResultCard.openTaskKey('task-legacy')));
      await pumpFrames(tester, 10);

      expect(find.byType(CollaborationMemberPage), findsOneWidget);
      expect(find.descendant(of: find.byType(CollaborationMemberPage), matching: find.text('未知')), findsOneWidget);
      expect(find.descendant(of: find.byType(CollaborationMemberPage), matching: find.text('已完成')), findsNothing);
      expect(find.descendant(of: find.byType(CollaborationMemberPage), matching: find.text('待开始')), findsNothing);
      expect(find.byKey(const ValueKey('collab-member-outcome-result')), findsNothing);
      expect(find.byKey(const ValueKey('collab-member-outcome-summary')), findsOneWidget);
    });

    testWidgets('native DSH subagent-settled card opens senderSessionId under current Lead without inferring taskId or child ID from text', (
      tester,
    ) async {
      usePhoneView(tester);
      final backend = FakeCollaborationBackend();

      await tester.pumpWidget(
        testApp(
          const Scaffold(
            body: SingleChildScrollView(
              padding: EdgeInsets.all(16),
              child: CollaborationResultCard(
                sessionId: 'lead-native',
                sourceKind: 'subagent-settled',
                text: 'Worker finished. taskId=fake-task senderSessionId=fake-from-text',
                sourceRaw: {
                  'kind': 'subagent-settled',
                  'form': 'notice',
                  'summary': 'Auth helper finished',
                  'senderSessionId': 'child-real-7',
                },
              ),
            ),
          ),
          overrides: [collaborationBackendProvider.overrideWithValue(backend)],
        ),
      );
      await pumpFrames(tester, 8);

      // Absent status -> Unknown ('未知'), never Completed or Pending.
      expect(find.text('Auth helper finished'), findsOneWidget);
      expect(find.text('未知'), findsOneWidget);
      expect(find.text('已完成'), findsNothing);
      expect(find.text('待开始'), findsNothing);

      // Must NOT infer a board taskId for ordinary native children.
      expect(find.byKey(CollaborationResultCard.openTaskKey('fake-task')), findsNothing);
      expect(find.byKey(CollaborationResultCard.toggleTranscriptKey('fake-task')), findsNothing);
      expect(find.byKey(CollaborationResultCard.openChildSessionKey('fake-from-text')), findsNothing);

      final openChildBtn = find.byKey(CollaborationResultCard.openChildSessionKey('child-real-7'));
      expect(openChildBtn, findsOneWidget);
      await tester.tap(openChildBtn);
      await pumpFrames(tester, 6);

      final container = ProviderScope.containerOf(tester.element(find.byType(CollaborationResultCard)), listen: false);
      expect(container.read(currentSessionProvider), 'child-real-7');
      expect(backend.boardCalls, isEmpty);
      expect(backend.transcriptCalls, isEmpty);
    });

    testWidgets('native report without a sender does not infer a child session from its text', (tester) async {
      usePhoneView(tester);
      final backend = FakeCollaborationBackend();
      await tester.pumpWidget(
        testApp(
          const Scaffold(
            body: CollaborationResultCard(
              sessionId: 'lead-native',
              sourceKind: 'subagent-settled',
              text: 'senderSessionId=fake-only-in-text',
              sourceRaw: {'kind': 'subagent-settled', 'form': 'notice', 'summary': 'Worker note'},
            ),
          ),
          overrides: [collaborationBackendProvider.overrideWithValue(backend)],
        ),
      );
      await pumpFrames(tester, 6);
      expect(find.byKey(CollaborationResultCard.openChildSessionKey('fake-only-in-text')), findsNothing);
    });

    testWidgets('collapsed external report copies full masked body without raw secrets or metadata', (tester) async {
      usePhoneView(tester);
      final copied = _captureClipboard(tester);
      final backend = FakeCollaborationBackend();

      const rawApiKey = 'sk-proj1234567890abcdefghijklmnop';
      const rawFoldedToken = 'ghp_1234567890abcdefghijklmnopqrstuvwxyz1234';
      const rawReport =
          'Line 1: Audit started with key $rawApiKey.\n'
          'Line 2: Checked auth middleware.\n'
          'Line 3: Verified session scoping.\n'
          'Line 4: Verified rate limits.\n'
          'Line 5: Verified error codes.\n'
          'Line 6: Verified response schema.\n'
          'Line 7: Folded finding details beyond line six.\n'
          'Line 8: Folded token $rawFoldedToken must stay masked on copy.\n';
      final expectedMasked = maskSecrets(rawReport.trim(), mark: '•');

      await tester.pumpWidget(
        testApp(
          const Scaffold(
            body: SingleChildScrollView(
              padding: EdgeInsets.all(16),
              child: CollaborationResultCard(
                sessionId: 'lead-1',
                text: rawReport,
                sourceRaw: {
                  'kind': 'dsh-go-collaboration',
                  'form': 'notice',
                  'leadId': 'lead-internal-id',
                  'taskId': 'task-secret-42',
                  'agent': 'claude',
                  'status': 'completed',
                  'summary': 'Metadata summary must not be copied',
                },
              ),
            ),
          ),
          overrides: [collaborationBackendProvider.overrideWithValue(backend)],
        ),
      );
      await pumpFrames(tester, 6);

      // Still folded/collapsed before tapping Copy report.
      expect(find.text('展开完整回报'), findsOneWidget);
      final copyBtn = find.byKey(CollaborationResultCard.copyReportKey);
      expect(copyBtn, findsOneWidget);
      expect(find.descendant(of: copyBtn, matching: find.text('复制回报')), findsOneWidget);

      await tester.tap(copyBtn);
      await pumpFrames(tester, 4);

      expect(copied, [expectedMasked]);
      expect(copied.single, contains('Folded finding details beyond line six.'));
      expect(copied.single, isNot(contains(rawApiKey)));
      expect(copied.single, isNot(contains(rawFoldedToken)));
      expect(copied.single, isNot(contains('lead-internal-id')));
      expect(copied.single, isNot(contains('task-secret-42')));
      expect(copied.single, isNot(contains('Metadata summary must not be copied')));
      expect(find.text('已复制'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('native subagent-settled report copies full masked body and blank report hides copy action', (
      tester,
    ) async {
      usePhoneView(tester);
      final copied = _captureClipboard(tester);
      final backend = FakeCollaborationBackend();

      const rawSecret = 'sk-native9876543210abcdefghijklmno';
      const nativeReport =
          'Step 1: Built module.\n'
          'Step 2: Ran unit tests.\n'
          'Step 3: Ran widget tests.\n'
          'Step 4: Checked lints.\n'
          'Step 5: Verified state restore.\n'
          'Step 6: Verified reconnect.\n'
          'Step 7: Folded native note with $rawSecret.\n'
          'Step 8: Final native conclusion.';
      final expectedMasked = maskSecrets(nativeReport.trim(), mark: '•');

      await tester.pumpWidget(
        testApp(
          const Scaffold(
            body: SingleChildScrollView(
              padding: EdgeInsets.all(16),
              child: Column(
                children: [
                  CollaborationResultCard(
                    sessionId: 'lead-native',
                    sourceKind: 'subagent-settled',
                    text: nativeReport,
                    sourceRaw: {
                      'kind': 'subagent-settled',
                      'form': 'notice',
                      'summary': 'Native worker done',
                      'senderSessionId': 'child-hidden-meta-9',
                    },
                  ),
                  SizedBox(height: 12),
                  CollaborationResultCard(
                    sessionId: 'lead-native',
                    sourceKind: 'subagent-settled',
                    text: '   \n  ',
                    sourceRaw: {
                      'kind': 'subagent-settled',
                      'form': 'notice',
                      'summary': 'Empty body summary',
                      'senderSessionId': 'child-empty-10',
                    },
                  ),
                ],
              ),
            ),
          ),
          overrides: [collaborationBackendProvider.overrideWithValue(backend)],
        ),
      );
      await pumpFrames(tester, 6);

      final nativeCard = find.byKey(CollaborationResultCard.cardKey('child-hidden-meta-9'));
      final emptyCard = find.byKey(CollaborationResultCard.cardKey('child-empty-10'));
      final nativeCopy = find.descendant(of: nativeCard, matching: find.byKey(CollaborationResultCard.copyReportKey));
      expect(nativeCopy, findsOneWidget);
      expect(find.descendant(of: emptyCard, matching: find.byKey(CollaborationResultCard.copyReportKey)), findsNothing);

      await tester.tap(nativeCopy);
      await pumpFrames(tester, 4);

      expect(copied, [expectedMasked]);
      expect(copied.single, contains('Final native conclusion.'));
      expect(copied.single, isNot(contains(rawSecret)));
      expect(copied.single, isNot(contains('child-hidden-meta-9')));
      expect(copied.single, isNot(contains('Native worker done')));
      expect(tester.takeException(), isNull);
    });

    testWidgets('Copy report is localized, semantically accessible, and clean at 274dp and 320dp large font', (
      tester,
    ) async {
      final copied = _captureClipboard(tester);
      final semantics = tester.ensureSemantics();
      try {
        for (final (width, textScale, locale, expectedLabel, expectedToast) in const [
          (274.0, 1.3, AppLocale.zhCN, '复制回报', '已复制'),
          (320.0, 1.5, AppLocale.en, 'Copy report', 'Copied'),
        ]) {
          AppLocale.use(locale);
          tester.view.devicePixelRatio = 2;
          tester.view.physicalSize = Size(width * 2, 760 * 2);
          addTearDown(tester.view.reset);

          const body = 'Compact screen report body that stays readable and copyable.';
          await tester.pumpWidget(
            testApp(
              MediaQuery(
                data: MediaQueryData(size: Size(width, 760), textScaler: TextScaler.linear(textScale)),
                child: const Scaffold(
                  body: SingleChildScrollView(
                    padding: EdgeInsets.all(16),
                    child: CollaborationResultCard(
                      sessionId: 'lead-narrow',
                      text: body,
                      sourceRaw: {
                        'kind': 'dsh-go-collaboration',
                        'leadId': 'lead-narrow',
                        'taskId': 'task-narrow-1',
                        'agent': 'codex',
                        'status': 'completed',
                        'summary': 'Narrow layout verification task',
                      },
                    ),
                  ),
                ),
              ),
              overrides: [collaborationBackendProvider.overrideWithValue(FakeCollaborationBackend())],
            ),
          );
          await pumpFrames(tester, 6);
          expect(tester.takeException(), isNull);

          final copyBtn = find.byKey(CollaborationResultCard.copyReportKey);
          expect(copyBtn, findsOneWidget);
          expect(find.descendant(of: copyBtn, matching: find.text(expectedLabel)), findsOneWidget);

          final node = tester.getSemantics(copyBtn);
          final data = node.getSemanticsData();
          expect(data.flagsCollection.isButton, isTrue);
          expect(data.hasAction(SemanticsAction.tap), isTrue);
          expect(data.label, contains(expectedLabel));

          await tester.ensureVisible(copyBtn);
          await tester.tap(copyBtn);
          await pumpFrames(tester, 4);
          expect(copied.last, body);
          expect(find.text(expectedToast), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      } finally {
        semantics.dispose();
      }
    });
  });
}
