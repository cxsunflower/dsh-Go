// Unit and widget tests for:
// * Topological DAG stage computation (`computeCollaborationDagStages`)
// * `CollaborationBoardView` Status List <-> DAG Flow switching & inline detail transcript
// * `CollaborationResultCard` strictly reading `sourceRaw` metadata (never reconstructing
//   IDs from message text), expanding inline provider transcripts, and navigating to
//   `CollaborationMemberPage` / `TeamPage(initialCollab: true)`

import 'package:dsh_app/state/collaboration_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/ui/agents/collaboration_board.dart';
import 'package:dsh_app/ui/agents/collaboration_member_page.dart';
import 'package:dsh_app/ui/agents/team_page.dart';
import 'package:dsh_app/ui/chat/widgets/collaboration_result_card.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart' show loadTestFonts, pumpFrames, testApp, usePhoneView;
import 'collaboration_acceptance_support.dart';

void main() {
  setUpAll(() async {
    await loadTestFonts();
  });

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
  });
}
