// Behavioral acceptance & regression widget tests for mixed-agent collaboration.
//
// Exercises real Flutter widgets (TeamPage, CollaborationBoardView,
// CreateCollaborationTaskSheet, LeadGoalSheet, CollaborationTaskDetailSheet,
// CollaborationMemberPage, CollaborationTerminalView), real Riverpod state
// controllers, and real TerminalAttachment pipes with backend/PTY overrides.
//
// Covers:
// 1. Host feature detection vs legacy/old host and host-advertised providers.
// 2. Real task creation, Lead goal dispatch arguments, and task actions.
// 3. Preserving the same terminalId and writable input across touch/raw switch.
// 4. Supplier-local colors (zero DSH accent leak, host CLI themes) and exact
//    native tool-name rendering for Claude Code, Codex, and Antigravity.

import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agents_state.dart';
import 'package:dsh_app/state/collaboration_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/ui/agents/collaboration_board.dart';
import 'package:dsh_app/ui/agents/collaboration_member_page.dart';
import 'package:dsh_app/ui/agents/collaboration_sheets.dart';
import 'package:dsh_app/ui/agents/provider_theme.dart';
import 'package:dsh_app/ui/agents/team_page.dart';
import 'package:dsh_app/ui/chat/widgets/live_clock.dart';
import 'package:dsh_app/ui/common/page_hero.dart';
import 'package:dsh_app/ui/common/segmented_pill.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart' show fakeConnection;
import 'collaboration_acceptance_support.dart';
import 'support.dart' show agentsNow, testsId;

void main() {
  setUp(() => runClock = () => agentsNow);
  tearDown(() => runClock = DateTime.now);

  group('Host feature detection and available providers', () {
    testWidgets('legacy host (board == null) keeps native 3-tab TeamPage without collaboration tab', (tester) async {
      final collaboration = FakeCollaborationBackend(board: null);
      await pumpCollaborationApp(
        tester,
        home: const TeamPage(),
        overrides: collaborationOverrides(collaboration: collaboration, team: sampleTeam(), messages: sampleMessages()),
      );

      final l10n = AppLocale.l10n;
      final pill = find.byWidgetPredicate((w) => w is SegmentedPill);
      expect(pill, findsOneWidget);
      expect(find.descendant(of: pill, matching: find.text(l10n.botsMembers)), findsOneWidget);
      expect(find.descendant(of: pill, matching: find.text(l10n.botsTasks)), findsOneWidget);
      expect(find.descendant(of: pill, matching: find.text(l10n.botsMessages)), findsOneWidget);
      expect(find.descendant(of: pill, matching: find.text(l10n.collabTab)), findsNothing);
      expect(find.byKey(CollaborationBoardView.boardKey), findsNothing);
      expect(collaboration.boardCalls, contains(parentId));
    });

    testWidgets('legacy host with native Agent Teams off keeps native TeamOff view', (tester) async {
      final collaboration = FakeCollaborationBackend(board: null);
      final installed = FakeInstalled([teamBundleOff]);
      await pumpCollaborationApp(
        tester,
        home: const TeamPage(),
        overrides: collaborationOverrides(collaboration: collaboration, team: null, installed: installed),
      );

      final l10n = AppLocale.l10n;
      expect(find.text(l10n.botsTeamNotEnabled), findsOneWidget);
      expect(find.text(l10n.botsTeamEnable), findsOneWidget);
      expect(find.byKey(CollaborationBoardView.boardKey), findsNothing);
    });

    testWidgets('capable host adds Collab tab and exposes only host-advertised providers', (tester) async {
      const claudeTask = CollaborationTask(
        id: 'task-claude-1',
        title: 'Audit login debounce',
        description: 'Inspect debounce timings and edge cases',
        agent: 'claude',
        status: 'running',
        write: false,
        terminalId: 'pty-claude-1',
      );
      const codexTask = CollaborationTask(
        id: 'task-codex-1',
        title: 'Patch submit lock',
        description: 'Add guard for double taps',
        agent: 'codex',
        status: 'pending',
        write: true,
        blockedBy: ['task-claude-1'],
        terminalId: 'pty-codex-1',
      );
      final collaboration = FakeCollaborationBackend(
        board: const CollaborationBoard(agents: ['dsh', 'claude', 'codex'], tasks: [claudeTask, codexTask]),
      );

      await pumpCollaborationApp(
        tester,
        home: const TeamPage(),
        overrides: collaborationOverrides(collaboration: collaboration, team: sampleTeam(), messages: sampleMessages()),
      );

      final l10n = AppLocale.l10n;
      final pill = find.byWidgetPredicate((w) => w is SegmentedPill);
      expect(find.descendant(of: pill, matching: find.text(l10n.collabTab)), findsOneWidget);

      await tester.tap(find.descendant(of: pill, matching: find.text(l10n.collabTab)));
      await settleCollaboration(tester);

      expect(find.byKey(CollaborationBoardView.boardKey), findsOneWidget);
      // Only host-advertised providers are rendered; antigravity is absent.
      expect(find.byKey(CollaborationBoardView.agentFilterKey('dsh')), findsOneWidget);
      expect(find.byKey(CollaborationBoardView.agentFilterKey('claude')), findsOneWidget);
      expect(find.byKey(CollaborationBoardView.agentFilterKey('codex')), findsOneWidget);
      expect(find.byKey(CollaborationBoardView.agentFilterKey('antigravity')), findsNothing);

      // Provider-authentic read-only mode label for Claude Code ("Plan mode" / "Plan 模式").
      expect(find.text(l10n.collabModeClaudePlan), findsOneWidget);

      // Filtering by Claude hides Codex tasks; selecting All restores both.
      await tester.tap(find.byKey(CollaborationBoardView.agentFilterKey('claude')));
      await settleCollaboration(tester);
      expect(find.byKey(CollaborationBoardView.taskRowKey('task-claude-1')), findsOneWidget);
      expect(find.byKey(CollaborationBoardView.taskRowKey('task-codex-1')), findsNothing);

      await tester.tap(find.byKey(CollaborationBoardView.agentFilterAllKey));
      await settleCollaboration(tester);
      expect(find.byKey(CollaborationBoardView.taskRowKey('task-claude-1')), findsOneWidget);
      expect(find.byKey(CollaborationBoardView.taskRowKey('task-codex-1')), findsOneWidget);

      // Create task sheet only offers host-advertised providers.
      await tester.tap(find.byKey(CollaborationBoardView.newTaskButtonKey));
      await settleCollaboration(tester);
      expect(find.byKey(CreateCollaborationTaskSheet.sheetKey), findsOneWidget);
      expect(find.byKey(CreateCollaborationTaskSheet.agentOptionKey('dsh')), findsOneWidget);
      expect(find.byKey(CreateCollaborationTaskSheet.agentOptionKey('claude')), findsOneWidget);
      expect(find.byKey(CreateCollaborationTaskSheet.agentOptionKey('codex')), findsOneWidget);
      expect(find.byKey(CreateCollaborationTaskSheet.agentOptionKey('antigravity')), findsNothing);

      // Dismiss and verify Lead goal sheet also restricts preferred providers to board.agents.
      Navigator.of(tester.element(find.byKey(CreateCollaborationTaskSheet.sheetKey))).pop();
      await settleCollaboration(tester);

      await tester.tap(find.byKey(CollaborationBoardView.leadGoalButtonKey));
      await settleCollaboration(tester);
      expect(find.byKey(LeadGoalSheet.sheetKey), findsOneWidget);
      expect(find.byKey(LeadGoalSheet.preferredAgentKey('dsh')), findsOneWidget);
      expect(find.byKey(LeadGoalSheet.preferredAgentKey('claude')), findsOneWidget);
      expect(find.byKey(LeadGoalSheet.preferredAgentKey('codex')), findsOneWidget);
      expect(find.byKey(LeadGoalSheet.preferredAgentKey('antigravity')), findsNothing);
    });

    testWidgets('capable host with native Agent Teams off surfaces board directly with opt-in banner', (tester) async {
      final collaboration = FakeCollaborationBackend(
        board: const CollaborationBoard(
          agents: ['dsh', 'antigravity'],
          tasks: [
            CollaborationTask(
              id: 'task-ag-1',
              title: 'Inspect layout overflow',
              description: 'Check narrow phone width',
              agent: 'antigravity',
              status: 'running',
              terminalId: 'pty-ag-1',
            ),
          ],
        ),
      );
      final installed = FakeInstalled([teamBundleOff]);

      await pumpCollaborationApp(
        tester,
        home: const TeamPage(),
        overrides: collaborationOverrides(collaboration: collaboration, team: null, installed: installed),
      );

      final l10n = AppLocale.l10n;
      expect(find.byKey(CollaborationBoardView.boardKey), findsOneWidget);
      expect(find.text(l10n.collabNativeTeamOffHint), findsOneWidget);
      expect(find.byKey(CollaborationBoardView.agentFilterKey('antigravity')), findsOneWidget);
      expect(find.byKey(CollaborationBoardView.agentFilterKey('claude')), findsNothing);
      expect(find.byKey(CollaborationBoardView.taskRowKey('task-ag-1')), findsOneWidget);

      await tester.tap(find.text(l10n.botsTeamEnable));
      await settleCollaboration(tester);
      expect(installed.switched, [(agentTeamBundle, true)]);
    });

    testWidgets('host refusal error stays surfaced on Collab tab and recovers on retry', (tester) async {
      final collaboration = FakeCollaborationBackend(
        boardError: const DshRemoteException('lead-not-found', 'Lead session not registered'),
      );

      await pumpCollaborationApp(
        tester,
        home: const TeamPage(),
        overrides: collaborationOverrides(collaboration: collaboration, team: sampleTeam()),
      );

      final l10n = AppLocale.l10n;
      final pill = find.byWidgetPredicate((w) => w is SegmentedPill);
      expect(find.descendant(of: pill, matching: find.text(l10n.collabTab)), findsOneWidget);

      await tester.tap(find.descendant(of: pill, matching: find.text(l10n.collabTab)));
      await settleCollaboration(tester);

      expect(find.text(l10n.collabBoardReadFailed), findsOneWidget);
      expect(find.text('Lead session not registered'), findsOneWidget);

      collaboration.boardError = null;
      collaboration.setBoard(
        const CollaborationBoard(
          agents: ['dsh', 'claude'],
          tasks: [
            CollaborationTask(
              id: 'recovered-1',
              title: 'Recovered task',
              description: '',
              agent: 'claude',
              status: 'pending',
            ),
          ],
        ),
      );

      await tester.tap(find.text(l10n.commonRetry));
      await settleCollaboration(tester);

      expect(find.byKey(CollaborationBoardView.boardKey), findsOneWidget);
      expect(find.byKey(CollaborationBoardView.taskRowKey('recovered-1')), findsOneWidget);
    });

    testWidgets('4th Collab tab hero reports real board stats while native tabs keep Team stats', (tester) async {
      // Native sampleTeam(): 3 members (1 running), 4 tasks, 1 completed.
      // Board: 4 agents, 5 tasks (2 running, 2 completed, 1 failed) — strictly unequal.
      final collaboration = FakeCollaborationBackend(
        board: const CollaborationBoard(
          agents: ['dsh', 'codex', 'antigravity', 'claude'],
          tasks: [
            CollaborationTask(id: 'b-1', title: 'Audit bridge', description: '', agent: 'claude', status: 'running'),
            CollaborationTask(id: 'b-2', title: 'Run widget test', description: '', agent: 'codex', status: 'running'),
            CollaborationTask(id: 'b-3', title: 'Check diff', description: '', agent: 'dsh', status: 'completed'),
            CollaborationTask(id: 'b-4', title: 'Verify layout', description: '', agent: 'antigravity', status: 'completed'),
            CollaborationTask(id: 'b-5', title: 'Smoke probe', description: '', agent: 'dsh', status: 'failed'),
          ],
        ),
      );

      await pumpCollaborationApp(
        tester,
        home: const TeamPage(),
        overrides: collaborationOverrides(collaboration: collaboration, team: sampleTeam(), messages: sampleMessages()),
      );

      final l10n = AppLocale.l10n;
      final hero = find.byType(PageHero);
      final pill = find.byWidgetPredicate((w) => w is SegmentedPill);
      Finder heroStat(String value, String label) => find.descendant(
        of: hero,
        matching: find.byWidgetPredicate((w) => w is HeroStat && w.value == value && w.label == label),
      );

      void expectNativeStats() {
        expect(heroStat('3', l10n.botsMembers), findsOneWidget);
        expect(heroStat('4', l10n.botsTasks), findsOneWidget);
        expect(heroStat('1', l10n.commonCompleted), findsOneWidget);
        expect(find.descendant(of: hero, matching: find.text(l10n.botsMembersWorking(1))), findsOneWidget);
        expect(heroStat('4', l10n.collabStatsAgents), findsNothing);
      }

      void expectBoardStats() {
        expect(heroStat('4', l10n.collabStatsAgents), findsOneWidget);
        expect(heroStat('5', l10n.collabStatsTasks), findsOneWidget);
        expect(heroStat('2', l10n.collabStatsDone), findsOneWidget);
        expect(find.descendant(of: hero, matching: find.text(l10n.collabRunningTasksCount(2))), findsOneWidget);
        expect(heroStat('3', l10n.botsMembers), findsNothing);
      }

      // Default Members tab, plus Tasks & Messages tabs, keep real native Team stats.
      expectNativeStats();
      await tester.tap(find.descendant(of: pill, matching: find.text(l10n.botsTasks)));
      await settleCollaboration(tester);
      expectNativeStats();

      await tester.tap(find.descendant(of: pill, matching: find.text(l10n.botsMessages)));
      await settleCollaboration(tester);
      expectNativeStats();

      // Switching to the 4th Collab tab switches the hero to the real board summary.
      await tester.tap(find.descendant(of: pill, matching: find.text(l10n.collabTab)));
      await settleCollaboration(tester);
      expectBoardStats();

      // Switching back restores native Team stats.
      await tester.tap(find.descendant(of: pill, matching: find.text(l10n.botsMembers)));
      await settleCollaboration(tester);
      expectNativeStats();
    });

    testWidgets('a failed collaboration task counts only on the collaboration tab and is not running', (tester) async {
      const team = TeamSnapshot(
        members: [TeamMember(id: parentId, name: 'lead', lead: true, phase: 'active')],
      );
      final collaboration = FakeCollaborationBackend(
        board: const CollaborationBoard(
          agents: ['dsh', 'codex', 'antigravity', 'claude'],
          tasks: [
            CollaborationTask(
              id: 'failed-1',
              title: 'Check the session',
              description: '',
              agent: 'dsh',
              status: 'failed',
            ),
          ],
        ),
      );
      await pumpCollaborationApp(
        tester,
        home: const TeamPage(),
        overrides: collaborationOverrides(collaboration: collaboration, team: team),
      );

      final l10n = AppLocale.l10n;
      final hero = find.byType(PageHero);
      final tabs = find.byWidgetPredicate((widget) => widget is SegmentedPill);
      void expectHeader(List<(String, String)> counts, String subtitle) {
        final stats = tester.widgetList<HeroStat>(find.descendant(of: hero, matching: find.byType(HeroStat)));
        expect(stats.map((stat) => (stat.value, stat.label)), orderedEquals(counts));
        expect(find.descendant(of: hero, matching: find.text(subtitle)), findsOneWidget);
      }

      final nativeCounts = [('1', l10n.botsMembers), ('0', l10n.botsTasks), ('0', l10n.commonCompleted)];
      expectHeader(nativeCounts, l10n.botsTeamStandby);
      await tester.tap(find.descendant(of: tabs, matching: find.text(l10n.collabTab)));
      await settleCollaboration(tester);
      expectHeader([
        ('4', l10n.collabStatsAgents),
        ('1', l10n.collabStatsTasks),
        ('0', l10n.collabStatsDone),
      ], l10n.collabIdleSummary);
      expect(find.byKey(CollaborationBoardView.taskRowKey('failed-1')), findsOneWidget);
      await tester.tap(find.descendant(of: tabs, matching: find.text(l10n.botsMembers)));
      await settleCollaboration(tester);
      expectHeader(nativeCounts, l10n.botsTeamStandby);
    });

    testWidgets('4th Collab tab omits false zero or native stats when board is unavailable', (tester) async {
      final collaboration = FakeCollaborationBackend(
        boardError: const DshRemoteException('lead-not-found', 'Lead session not registered'),
      );

      await pumpCollaborationApp(
        tester,
        home: const TeamPage(),
        overrides: collaborationOverrides(collaboration: collaboration, team: sampleTeam()),
      );

      final l10n = AppLocale.l10n;
      final hero = find.byType(PageHero);
      final pill = find.byWidgetPredicate((w) => w is SegmentedPill);

      await tester.tap(find.descendant(of: pill, matching: find.text(l10n.collabTab)));
      await settleCollaboration(tester);

      expect(find.descendant(of: hero, matching: find.byType(HeroStat)), findsNothing);
      expect(find.descendant(of: hero, matching: find.text(l10n.botsMembersWorking(1))), findsNothing);
      expect(find.descendant(of: hero, matching: find.text(l10n.collabIdleSummary)), findsNothing);
    });

    testWidgets('slow collaboration probe does not hide already-available native Team-off UI', (tester) async {
      final gateOff = Completer<CollaborationBoard?>();
      final slowOff = _GatedCollaborationBackend(gateOff.future);
      await pumpCollaborationApp(
        tester,
        home: const TeamPage(),
        overrides: collaborationOverrides(
          collaboration: slowOff,
          team: null,
          installed: FakeInstalled([teamBundleOff]),
        ),
      );

      final l10n = AppLocale.l10n;
      // Native Team-off UI renders immediately instead of spinning on a slow board probe.
      expect(find.text(l10n.botsTeamNotEnabled), findsOneWidget);
      expect(find.text(l10n.botsTeamEnable), findsOneWidget);

      // Once the slow host responds with a board, the mixed board surfaces cleanly.
      gateOff.complete(const CollaborationBoard(agents: ['dsh', 'codex'], tasks: []));
      await settleCollaboration(tester);
      expect(find.byKey(CollaborationBoardView.boardKey), findsOneWidget);
    });

    testWidgets('slow collaboration probe keeps already-available native Team tabs visible', (tester) async {
      final gateOn = Completer<CollaborationBoard?>();
      final slowOn = _GatedCollaborationBackend(gateOn.future);
      await pumpCollaborationApp(
        tester,
        home: const TeamPage(),
        overrides: collaborationOverrides(collaboration: slowOn, team: sampleTeam(), messages: sampleMessages()),
      );

      final l10n = AppLocale.l10n;
      final pill = find.byWidgetPredicate((w) => w is SegmentedPill);
      expect(find.descendant(of: pill, matching: find.text(l10n.botsMembers)), findsOneWidget);
      expect(find.descendant(of: pill, matching: find.text(l10n.collabTab)), findsNothing);

      gateOn.complete(const CollaborationBoard(agents: ['dsh', 'codex'], tasks: []));
      await settleCollaboration(tester);
      expect(find.descendant(of: pill, matching: find.text(l10n.collabTab)), findsOneWidget);
    });
  });

  group('Real task creation, Lead goal dispatch arguments, and task actions', () {
    testWidgets('CreateCollaborationTaskSheet validates empty title and dispatches exact createTask arguments', (
      tester,
    ) async {
      const upstreamDesign = CollaborationTask(
        id: 'design-1',
        title: 'API schema draft',
        description: 'Schema changes in branch',
        agent: 'dsh',
        status: 'completed',
        write: true,
        sessionId: testsId,
      );
      const prereqImpl = CollaborationTask(
        id: 'impl-2',
        title: 'Implement bridge route',
        description: 'Wire POST handler',
        agent: 'codex',
        status: 'running',
        write: true,
        terminalId: 'pty-codex-2',
      );
      final collaboration = FakeCollaborationBackend(
        board: const CollaborationBoard(agents: ['dsh', 'claude', 'codex'], tasks: [upstreamDesign, prereqImpl]),
      );

      await pumpCollaborationApp(
        tester,
        home: const TeamPage(),
        overrides: collaborationOverrides(collaboration: collaboration, team: null),
      );

      final l10n = AppLocale.l10n;
      await tester.tap(find.byKey(CollaborationBoardView.newTaskButtonKey));
      await settleCollaboration(tester);

      // Submitting with empty title triggers validation without hitting backend.
      final submitFinder = find.byKey(CreateCollaborationTaskSheet.submitButtonKey);
      await tester.ensureVisible(submitFinder);
      await tester.tap(submitFinder);
      await settleCollaboration(tester);
      expect(find.text(l10n.collabTitleRequired), findsOneWidget);
      expect(collaboration.createdTasks, isEmpty);

      // Select Claude Code, enter title & description, enable write, pick dependency & upstream source worktree.
      final claudeChoice = find.byKey(CreateCollaborationTaskSheet.agentOptionKey('claude'));
      await tester.ensureVisible(claudeChoice);
      await tester.tap(claudeChoice);
      await tester.pump();

      await tester.enterText(find.byKey(CreateCollaborationTaskSheet.titleFieldKey), '  Review bridge contract  ');
      await tester.enterText(
        find.byKey(CreateCollaborationTaskSheet.descriptionFieldKey),
        'Verify error codes and requestId idempotency',
      );

      final writeSwitch = find.byKey(CreateCollaborationTaskSheet.writeSwitchKey);
      await tester.ensureVisible(writeSwitch);
      await tester.tap(writeSwitch);
      await tester.pump();

      final depChip = find.byKey(CreateCollaborationTaskSheet.dependencyOptionKey('impl-2'));
      await tester.ensureVisible(depChip);
      await tester.pump();
      await tester.tap(depChip);
      await tester.pump();

      final sourceChip = find.byKey(CreateCollaborationTaskSheet.sourceOptionKey('design-1'));
      await tester.ensureVisible(sourceChip);
      await tester.pump();
      await tester.tap(sourceChip);
      await tester.pump();

      await tester.ensureVisible(submitFinder);
      await tester.pump();
      await tester.tap(submitFinder);
      await settleCollaboration(tester);

      expect(find.byKey(CreateCollaborationTaskSheet.sheetKey), findsNothing);
      expect(collaboration.createdTasks, hasLength(1));
      final call = collaboration.createdTasks.single;
      expect(call.leadId, parentId);
      expect(call.requestId, isNotEmpty);
      expect(call.agent, 'claude');
      expect(call.title, 'Review bridge contract');
      expect(call.description, 'Verify error codes and requestId idempotency');
      expect(call.write, isTrue);
      expect(call.blockedBy, ['impl-2']);
      expect(call.sourceTaskId, 'design-1');

      // Newly created task appears on the live board.
      expect(find.text('Review bridge contract'), findsOneWidget);
    });

    testWidgets('LeadGoalSheet validates empty goal and dispatches formatted goal prompt with preferred agents', (
      tester,
    ) async {
      final collaboration = FakeCollaborationBackend(
        board: const CollaborationBoard(agents: ['dsh', 'claude', 'codex', 'antigravity'], tasks: []),
      );

      await pumpCollaborationApp(
        tester,
        home: const TeamPage(),
        overrides: collaborationOverrides(collaboration: collaboration, team: null),
      );

      final l10n = AppLocale.l10n;
      await tester.tap(find.byKey(CollaborationBoardView.leadGoalButtonKey));
      await settleCollaboration(tester);
      expect(find.byKey(LeadGoalSheet.sheetKey), findsOneWidget);

      final submitFinder = find.byKey(LeadGoalSheet.submitButtonKey);
      await tester.ensureVisible(submitFinder);
      await tester.tap(submitFinder);
      await settleCollaboration(tester);
      expect(find.text(l10n.collabGoalRequired), findsOneWidget);
      expect(collaboration.sentLeadGoals, isEmpty);

      const goalText = 'Implement collaboration UI and verify shared terminal continuity';
      await tester.enterText(find.byKey(LeadGoalSheet.goalFieldKey), goalText);

      // Tap in reverse order to also verify preferredAgents preserves host order.
      await tester.ensureVisible(find.byKey(LeadGoalSheet.preferredAgentKey('codex')));
      await tester.tap(find.byKey(LeadGoalSheet.preferredAgentKey('codex')));
      await tester.pump();
      await tester.tap(find.byKey(LeadGoalSheet.preferredAgentKey('claude')));
      await tester.pump();

      await tester.ensureVisible(submitFinder);
      await tester.tap(submitFinder);
      await settleCollaboration(tester);

      expect(find.byKey(LeadGoalSheet.sheetKey), findsNothing);
      expect(collaboration.sentLeadGoals, hasLength(1));
      final goalCall = collaboration.sentLeadGoals.single;
      expect(goalCall.leadId, parentId);
      expect(goalCall.requestId, isNotNull);
      expect(goalCall.requestId, isNotEmpty);
      expect(
        goalCall.text,
        formatLeadGoalPrompt(
          goal: goalText,
          availableAgents: const ['dsh', 'claude', 'codex', 'antigravity'],
          preferredAgents: const ['claude', 'codex'],
        ),
      );
      expect(goalCall.text, contains('Preferred agents: claude, codex'));
      expect(goalCall.text, contains('Goal:\n$goalText'));
      expect(find.text(l10n.collabGoalSent), findsOneWidget);
      expect(find.text(l10n.collabGoalOpenLead), findsOneWidget);
      expect(tester.widget<SnackBar>(find.byType(SnackBar)).persist, isFalse);

      // Finite acknowledgement: dismisses automatically instead of persisting indefinitely.
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text(l10n.collabGoalSent), findsNothing);
    });

    testWidgets('task detail sheet completes and cancels tasks with real backend mutations', (tester) async {
      final collaboration = FakeCollaborationBackend(
        board: const CollaborationBoard(
          agents: ['dsh', 'codex'],
          tasks: [
            CollaborationTask(
              id: 'task-complete-me',
              title: 'Finish migration',
              description: 'Run verification script',
              agent: 'codex',
              status: 'running',
              write: true,
              terminalId: 'pty-1',
            ),
            CollaborationTask(
              id: 'task-cancel-me',
              title: 'Obsolete exploration',
              description: 'Superseded by new plan',
              agent: 'codex',
              status: 'running',
              terminalId: 'pty-2',
            ),
          ],
        ),
      );

      await pumpCollaborationApp(
        tester,
        home: const TeamPage(),
        overrides: collaborationOverrides(collaboration: collaboration, team: null),
      );

      // Complete first task.
      await tester.tap(find.byKey(CollaborationBoardView.taskActionKey('task-complete-me')));
      await settleCollaboration(tester);
      expect(find.byKey(CollaborationTaskDetailSheet.sheetKey), findsOneWidget);

      final completeBtn = find.byKey(CollaborationBoardView.taskCompleteKey('task-complete-me'));
      await tester.ensureVisible(completeBtn);
      await tester.tap(completeBtn);
      await settleCollaboration(tester);

      expect(collaboration.updatedTasks, hasLength(1));
      expect(collaboration.updatedTasks.first.leadId, parentId);
      expect(collaboration.updatedTasks.first.taskId, 'task-complete-me');
      expect(collaboration.updatedTasks.first.action, 'complete');
      expect(collaboration.updatedTasks.first.requestId, isNotEmpty);

      // Cancel second task (requires confirmation dialog).
      await tester.tap(find.byKey(CollaborationBoardView.taskActionKey('task-cancel-me')));
      await settleCollaboration(tester);
      final cancelBtn = find.byKey(CollaborationBoardView.taskCancelKey('task-cancel-me'));
      await tester.ensureVisible(cancelBtn);
      await tester.tap(cancelBtn);
      await settleCollaboration(tester);

      final confirmDialog = find.byType(AlertDialog);
      expect(confirmDialog, findsOneWidget);
      await tester.tap(find.descendant(of: confirmDialog, matching: find.byType(FilledButton)));
      await settleCollaboration(tester);

      expect(collaboration.updatedTasks, hasLength(2));
      expect(collaboration.updatedTasks[1].taskId, 'task-cancel-me');
      expect(collaboration.updatedTasks[1].action, 'cancel');
      expect(collaboration.updatedTasks[1].requestId, isNotEmpty);
    });

    testWidgets('tapping a DSH collaboration task opens its real subagent child session', (tester) async {
      final collaboration = FakeCollaborationBackend(
        board: const CollaborationBoard(
          agents: ['dsh', 'claude'],
          tasks: [
            CollaborationTask(
              id: 'task-dsh-child',
              title: 'Write widget tests',
              description: 'Run flutter test',
              agent: 'dsh',
              status: 'running',
              sessionId: testsId,
            ),
          ],
        ),
      );

      await pumpCollaborationApp(
        tester,
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => Navigator.of(context).push(TeamPage.route()),
                child: const Text('open-team'),
              ),
            ),
          ),
        ),
        overrides: collaborationOverrides(collaboration: collaboration, team: null),
      );

      await tester.tap(find.text('open-team'));
      await settleCollaboration(tester);
      final container = ProviderScope.containerOf(tester.element(find.byType(TeamPage)));

      await tester.tap(find.byKey(CollaborationBoardView.taskRowKey('task-dsh-child')));
      await settleCollaboration(tester);

      expect(find.byType(TeamPage), findsNothing);
      expect(container.read(currentSessionProvider), testsId);
      expect(fakeConnection.client.subagentRoute(testsId)?.parentSessionId, parentId);
    });
  });

  group('Shared terminalId and writable input continuity across touch/raw switch', () {
    testWidgets('touch -> raw -> touch keeps the exact same terminalId, single attachment, and writable input', (
      tester,
    ) async {
      final previousPoll = CollaborationTranscriptController.pollInterval;
      CollaborationTranscriptController.pollInterval = const Duration(milliseconds: 90);
      addTearDown(() => CollaborationTranscriptController.pollInterval = previousPoll);

      const terminalId = 'pty-claude-shared-7';
      const task = CollaborationTask(
        id: 'task-claude-live',
        title: 'Inspect bridge errors',
        description: 'Keep PTY alive across views',
        agent: 'claude',
        status: 'running',
        write: true,
        terminalId: terminalId,
      );
      final collaboration = FakeCollaborationBackend(
        board: const CollaborationBoard(agents: ['dsh', 'claude'], tasks: [task]),
        transcripts: {
          task.id: const [
            CollaborationItem(id: 'u1', kind: 'user', title: '', text: 'Check error handling'),
            CollaborationItem(id: 't1', kind: 'tool', title: 'Read', text: 'lib/index.js'),
            CollaborationItem(id: 'a1', kind: 'assistant', title: '', text: 'Reviewing bridge routes now.'),
          ],
        },
      );
      final terminalBackend = fakeCollaborationTerminalBackend(
        screensByTerminalId: {terminalId: 'claude> listening on shared PTY\r\n'},
      );

      final container = await pumpCollaborationApp(
        tester,
        home: const CollaborationMemberPage(leadId: parentId, task: task),
        overrides: collaborationOverrides(collaboration: collaboration, terminal: terminalBackend, team: null),
      );

      // 1. Retained and attached to the exact task.terminalId; never creates or closes a PTY.
      expect(terminalBackend.calls, contains('retain:$terminalId'));
      expect(terminalBackend.calls, contains('attach:$terminalId'));
      expect(terminalBackend.calls, isNot(contains('create')));
      expect(terminalBackend.calls, isNot(contains('close:$terminalId')));
      expect(terminalBackend.attaches, hasLength(1));
      final sharedAttach = terminalBackend.attaches.single;
      expect(sharedAttach.id, terminalId);

      // 2. Touch composer writes directly into the shared PTY with CR.
      await tester.enterText(find.byKey(const ValueKey('collab-member-composer')), 'focus on 404 handling');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('collab-member-send')));
      await settleCollaboration(tester);

      expect(sharedAttach.written, 'focus on 404 handling\r');
      final composerField = tester.widget<TextField>(find.byKey(const ValueKey('collab-member-composer')));
      expect(composerField.controller?.text, isEmpty);

      // 3. Switch to Raw Terminal view via mode switcher.
      await tester.tap(find.byKey(const ValueKey('collab-member-mode-terminal')));
      await settleCollaboration(tester);

      expect(find.byKey(const ValueKey('collab-terminal-shell')), findsOneWidget);
      // Same single attachment, never recreated, never closed, never cancelled.
      expect(terminalBackend.attaches, hasLength(1));
      expect(identical(terminalBackend.attaches.single, sharedAttach), isTrue);
      expect(sharedAttach.cancelled, isFalse);
      expect(terminalBackend.calls, isNot(contains('create')));
      expect(terminalBackend.calls, isNot(contains('close:$terminalId')));

      // Transcript polling is strictly paused while Raw Terminal is shown.
      final pollsBeforeRawWait = collaboration.transcriptCalls.length;
      await tester.pump(const Duration(milliseconds: 260));
      expect(collaboration.transcriptCalls.length, pollsBeforeRawWait);

      // Live PTY output streams into the attached emulator.
      sharedAttach.output('PATCH_OK_MARKER\r\n');
      await tester.pump();
      final terminalKey = (leadId: parentId, terminalId: terminalId);
      final liveState = container.read(taskTerminalProvider(terminalKey));
      expect(liveState.canType, isTrue);
      expect(liveState.terminal.buffer.getText(), contains('PATCH_OK_MARKER'));

      // Raw terminal extra keys write to the exact same PTY attachment.
      await tester.tap(find.byKey(const ValueKey('collab-terminal-key-tab')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('collab-terminal-key-esc')));
      await tester.pump();
      expect(sharedAttach.written, 'focus on 404 handling\r\t\x1b');

      // 4. Switch back to Touch view: same terminalId & attachment stay writable, polling resumes.
      await tester.tap(find.byKey(const ValueKey('collab-member-mode-transcript')));
      await settleCollaboration(tester);

      expect(terminalBackend.attaches, hasLength(1));
      expect(identical(terminalBackend.attaches.single, sharedAttach), isTrue);
      expect(sharedAttach.cancelled, isFalse);

      await tester.enterText(find.byKey(const ValueKey('collab-member-composer')), 'looks good, continue');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('collab-member-send')));
      await settleCollaboration(tester);

      expect(sharedAttach.written, 'focus on 404 handling\r\t\x1blooks good, continue\r');

      // Polling resumed after returning to Touch view.
      await tester.pump(const Duration(milliseconds: 140));
      expect(collaboration.transcriptCalls.length, greaterThan(pollsBeforeRawWait));
    });

    testWidgets('read-only lock toggles writability and takeover reconnects to the same terminalId', (tester) async {
      const terminalId = 'pty-codex-shared-9';
      const task = CollaborationTask(
        id: 'task-codex-lock',
        title: 'Run integration suite',
        description: 'Interactive terminal control',
        agent: 'codex',
        status: 'running',
        write: true,
        terminalId: terminalId,
      );
      final collaboration = FakeCollaborationBackend(
        board: const CollaborationBoard(agents: ['dsh', 'codex'], tasks: [task]),
        transcripts: {task.id: const []},
      );
      final terminalBackend = fakeCollaborationTerminalBackend(
        screensByTerminalId: {terminalId: 'codex> waiting for confirmation\r\n'},
      );

      final container = await pumpCollaborationApp(
        tester,
        home: const CollaborationMemberPage(
          leadId: parentId,
          task: task,
          initialMode: CollaborationMemberViewMode.terminal,
        ),
        overrides: collaborationOverrides(collaboration: collaboration, terminal: terminalBackend, team: null),
      );

      final terminalKey = (leadId: parentId, terminalId: terminalId);
      final attach1 = terminalBackend.attaches.single;

      // Toggle read-only lock ON: blocks keystrokes and disables touch composer.
      await tester.tap(find.byKey(const ValueKey('collab-terminal-readonly-toggle')));
      await settleCollaboration(tester);
      expect(container.read(taskTerminalProvider(terminalKey)).readOnlyLocked, isTrue);
      expect(container.read(taskTerminalProvider(terminalKey)).canType, isFalse);
      expect(container.read(taskTerminalProvider(terminalKey).notifier).sendRaw('blocked'), isFalse);
      expect(attach1.written, isEmpty);

      // Unlock input: writable again on the same attachment.
      await tester.tap(find.byKey(const ValueKey('collab-terminal-readonly-toggle')));
      await settleCollaboration(tester);
      expect(container.read(taskTerminalProvider(terminalKey)).canType, isTrue);

      // Simulate another client taking input control (`writable: false`).
      attach1.state(infoJson(terminalId, state: 'running'), writable: false);
      await settleCollaboration(tester);
      expect(container.read(taskTerminalProvider(terminalKey)).takenByOther, isTrue);
      expect(find.byKey(const ValueKey('collab-terminal-takeover')), findsOneWidget);

      // Tap takeover: reconnects to the EXACT same terminalId, never calls create or close.
      await tester.tap(find.byKey(const ValueKey('collab-terminal-takeover')));
      await settleCollaboration(tester);
      expect(terminalBackend.calls, isNot(contains('create')));
      expect(terminalBackend.calls, isNot(contains('close:$terminalId')));
      expect(terminalBackend.attaches.last.id, terminalId);
      expect(container.read(taskTerminalProvider(terminalKey)).canType, isTrue);
    });

    testWidgets('tapping an external task on the board opens CollaborationMemberPage bound to its terminalId', (
      tester,
    ) async {
      const terminalId = 'pty-antigravity-board-3';
      const externalTask = CollaborationTask(
        id: 'task-ag-board',
        title: 'Inspect touch targets',
        description: 'Verify button sizes',
        agent: 'antigravity',
        status: 'running',
        write: false,
        terminalId: terminalId,
      );
      final collaboration = FakeCollaborationBackend(
        board: const CollaborationBoard(agents: ['dsh', 'antigravity'], tasks: [externalTask]),
        transcripts: {
          externalTask.id: const [
            CollaborationItem(id: 'ag-1', kind: 'tool', title: 'read_file', text: 'lib/ui/agents/team_page.dart'),
          ],
        },
      );
      final terminalBackend = fakeCollaborationTerminalBackend(
        screensByTerminalId: {terminalId: 'antigravity> scanning\r\n'},
      );

      await pumpCollaborationApp(
        tester,
        home: const TeamPage(),
        overrides: collaborationOverrides(collaboration: collaboration, terminal: terminalBackend, team: null),
      );

      // Tap external task row -> pushes CollaborationMemberPage.
      await tester.tap(find.byKey(CollaborationBoardView.taskRowKey(externalTask.id)));
      await settleCollaboration(tester);

      expect(find.byType(CollaborationMemberPage), findsOneWidget);
      expect(find.text('read_file'), findsOneWidget);
      expect(terminalBackend.attaches, hasLength(1));
      expect(terminalBackend.attaches.single.id, terminalId);
      final attach = terminalBackend.attaches.single;

      // Tap running-terminal banner CTA -> opens raw terminal on the exact same attachment.
      await tester.tap(find.byKey(const ValueKey('collab-member-banner-open-terminal')));
      await settleCollaboration(tester);

      expect(find.byKey(const ValueKey('collab-terminal-shell')), findsOneWidget);
      expect(terminalBackend.attaches, hasLength(1));
      expect(identical(terminalBackend.attaches.single, attach), isTrue);
      expect(terminalBackend.calls, isNot(contains('create')));
    });
  });

  group('Supplier-local colors and real tool-name rendering', () {
    testWidgets('external providers render DSH native touch theme and distinct vendor terminal palettes', (tester) async {
      // Choose a distinctive DSH accent (amber) to verify touch UI inherits DSH theme while raw xterm uses vendor palette.
      const dshAccent = AppAccent.amber;

      for (final brightness in const [Brightness.light, Brightness.dark]) {
        final expectedDshTheme = brightness == Brightness.dark
            ? buildDarkTheme(accent: dshAccent)
            : buildLightTheme(accent: dshAccent);
        final seenTerminalBackgrounds = <String, Color>{};

        for (final agentId in const ['claude', 'codex', 'antigravity']) {
          final terminalId = 'pty-$agentId-${brightness.name}-theme';
          final task = CollaborationTask(
            id: 'task-$agentId-${brightness.name}-theme',
            title: '$agentId visual check',
            description: '',
            agent: agentId,
            status: 'running',
            terminalId: terminalId,
          );
          final collaboration = FakeCollaborationBackend(
            board: CollaborationBoard(agents: ['dsh', agentId], tasks: [task]),
            transcripts: {
              task.id: const [CollaborationItem(id: 'm1', kind: 'assistant', title: '', text: 'Ready.')],
            },
          );
          final terminalBackend = fakeCollaborationTerminalBackend(
            screensByTerminalId: {terminalId: '$agentId> ok\r\n'},
          );

          await pumpCollaborationApp(
            tester,
            accent: dshAccent,
            brightness: brightness,
            home: CollaborationMemberPage(leadId: parentId, task: task),
            overrides: collaborationOverrides(collaboration: collaboration, terminal: terminalBackend, team: null),
          );

          final expectedSpec = ProviderVisualSpec.of(agentId, brightness);
          final scaffoldFinder = find.byKey(
            ValueKey('collab-member-page-${expectedSpec.agentId}-${expectedSpec.themeId}'),
          );
          expect(scaffoldFinder, findsOneWidget);

          final scaffold = tester.widget<Scaffold>(scaffoldFinder);
          expect(scaffold.backgroundColor, expectedDshTheme.scaffoldBackgroundColor);

          final memberTheme = Theme.of(tester.element(find.byKey(ValueKey('collab-member-header-$agentId'))));
          expect(memberTheme.colorScheme.primary, expectedDshTheme.colorScheme.primary);
          expect(memberTheme.scaffoldBackgroundColor, expectedDshTheme.scaffoldBackgroundColor);

          // Switch to raw terminal and verify vendor terminal palette background.
          await tester.tap(find.byKey(const ValueKey('collab-member-mode-terminal')));
          await settleCollaboration(tester);

          final shellBox = tester.widget<DecoratedBox>(find.byKey(const ValueKey('collab-terminal-shell')));
          final shellBg = (shellBox.decoration as BoxDecoration).color;
          expect(shellBg, expectedSpec.terminalPalette.background);
          expect(shellBg, isNot(dshAccent.seedFor(brightness)));

          seenTerminalBackgrounds[agentId] = shellBg!;
        }

        // All three external providers have distinct vendor terminal backgrounds.
        expect(seenTerminalBackgrounds.values.toSet(), hasLength(3));
      }
    });

    testWidgets('host-selected CLI themes from CollaborationBoard.themes apply to xterm while touch UI keeps DSH theme', (
      tester,
    ) async {
      const boardThemes = {
        'claude': 'light-daltonized',
        'codex': 'solarized-dark',
        'antigravity': 'tokyo-night',
      };
      final expectedDshTheme = buildLightTheme(accent: AppAccent.dusk);

      for (final entry in boardThemes.entries) {
        final agentId = entry.key;
        final hostTheme = entry.value;
        final terminalId = 'pty-$agentId-host-theme';
        final task = CollaborationTask(
          id: 'task-$agentId-host-theme',
          title: '$agentId host theme check',
          description: '',
          agent: agentId,
          status: 'running',
          terminalId: terminalId,
        );
        final collaboration = FakeCollaborationBackend(
          board: CollaborationBoard(agents: ['dsh', agentId], tasks: [task], themes: boardThemes),
          transcripts: {
            task.id: const [CollaborationItem(id: 'm1', kind: 'assistant', title: '', text: 'Theme check.')],
          },
        );
        final terminalBackend = fakeCollaborationTerminalBackend(
          screensByTerminalId: {terminalId: '$agentId> themed\r\n'},
        );

        // Omit explicit hostTheme on CollaborationMemberPage so it resolves from board.themes[agentId].
        await pumpCollaborationApp(
          tester,
          accent: AppAccent.dusk,
          brightness: Brightness.light,
          home: CollaborationMemberPage(leadId: parentId, task: task),
          overrides: collaborationOverrides(collaboration: collaboration, terminal: terminalBackend, team: null),
        );

        final expectedSpec = ProviderVisualSpec.of(agentId, Brightness.light, hostTheme: hostTheme);
        expect(
          find.byKey(ValueKey('collab-member-page-${expectedSpec.agentId}-${expectedSpec.themeId}')),
          findsOneWidget,
        );
        final memberTheme = Theme.of(tester.element(find.byKey(ValueKey('collab-member-header-$agentId'))));
        expect(memberTheme.brightness, Brightness.light);
        expect(memberTheme.colorScheme.primary, expectedDshTheme.colorScheme.primary);
        expect(memberTheme.scaffoldBackgroundColor, expectedDshTheme.scaffoldBackgroundColor);

        await tester.tap(find.byKey(const ValueKey('collab-member-mode-terminal')));
        await settleCollaboration(tester);

        final shellBox = tester.widget<DecoratedBox>(find.byKey(const ValueKey('collab-terminal-shell')));
        expect((shellBox.decoration as BoxDecoration).color, expectedSpec.terminalPalette.background);
      }
    });

    testWidgets('renders real native tool names and ordered transcript items across Claude, Codex, and Antigravity', (
      tester,
    ) async {
      final cases = <({String agent, List<CollaborationItem> items, List<String> expectedTools})>[
        (
          agent: 'claude',
          items: const [
            CollaborationItem(id: 'c-u1', kind: 'user', title: '', text: 'Check login debounce'),
            CollaborationItem(id: 'c-t1', kind: 'tool', title: 'Read', text: ''),
            CollaborationItem(id: 'c-r1', kind: 'tool-result', title: '', text: 'Completed'),
            CollaborationItem(id: 'c-t2', kind: 'tool', title: 'Edit', text: ''),
            CollaborationItem(id: 'c-t3', kind: 'tool', title: 'Bash', text: ''),
            CollaborationItem(id: 'c-a1', kind: 'assistant', title: '', text: 'Debounce guard verified.'),
          ],
          expectedTools: const ['Read', 'Edit', 'Bash'],
        ),
        (
          agent: 'codex',
          items: const [
            CollaborationItem(id: 'x-u1', kind: 'user', title: '', text: 'Run tests and patch'),
            CollaborationItem(id: 'x-t1', kind: 'tool', title: 'exec_command', text: ''),
            CollaborationItem(id: 'x-r1', kind: 'tool-result', title: '', text: ''),
            CollaborationItem(id: 'x-t2', kind: 'tool', title: 'apply_patch', text: ''),
            CollaborationItem(id: 'x-t3', kind: 'tool', title: 'commandExecution', text: ''),
            CollaborationItem(id: 'x-a1', kind: 'assistant', title: '', text: 'Tests pass.'),
          ],
          expectedTools: const ['exec_command', 'apply_patch', 'commandExecution'],
        ),
        (
          agent: 'antigravity',
          items: const [
            CollaborationItem(id: 'a-u1', kind: 'user', title: '', text: 'Audit widget tree'),
            CollaborationItem(id: 'a-t1', kind: 'tool', title: 'read_file', text: ''),
            CollaborationItem(id: 'a-t2', kind: 'tool', title: 'run_command', text: ''),
            CollaborationItem(id: 'a-a1', kind: 'assistant', title: '', text: 'Widget tree verified.'),
          ],
          expectedTools: const ['read_file', 'run_command'],
        ),
      ];

      for (final testCase in cases) {
        final task = CollaborationTask(
          id: 'task-tools-${testCase.agent}',
          title: '${testCase.agent} tool rendering',
          description: '',
          agent: testCase.agent,
          status: 'completed',
          terminalId: 'pty-tools-${testCase.agent}',
        );
        final collaboration = FakeCollaborationBackend(
          board: CollaborationBoard(agents: ['dsh', testCase.agent], tasks: [task]),
          transcripts: {task.id: testCase.items},
        );
        final terminalBackend = fakeCollaborationTerminalBackend(
          screensByTerminalId: {task.terminalId!: ''},
          statesByTerminalId: {task.terminalId!: 'exited'},
        );

        await pumpCollaborationApp(
          tester,
          home: CollaborationMemberPage(leadId: parentId, task: task),
          overrides: collaborationOverrides(collaboration: collaboration, terminal: terminalBackend, team: null),
        );

        expect(find.byKey(ValueKey('collab-member-transcript-${testCase.agent}')), findsOneWidget);

        // Verify every real tool name is rendered verbatim and in host order.
        double? previousY;
        for (final toolName in testCase.expectedTools) {
          final finder = find.text(toolName);
          expect(finder, findsOneWidget, reason: '${testCase.agent} should render native tool "$toolName"');
          final topY = tester.getTopLeft(finder).dy;
          if (previousY != null) {
            expect(topY, greaterThan(previousY), reason: '${testCase.agent} tool "$toolName" must preserve host order');
          }
          previousY = topY;
        }

        // Verify user and assistant text also rendered verbatim.
        expect(find.text(testCase.items.first.text), findsOneWidget);
        expect(find.text(testCase.items.last.text), findsOneWidget);
      }
    });

    testWidgets('orchestration message language can be chosen as Chinese or English in sheets', (tester) async {
      final collaboration = FakeCollaborationBackend(
        board: const CollaborationBoard(agents: ['dsh', 'claude'], tasks: []),
      );
      await pumpCollaborationApp(
        tester,
        home: const TeamPage(initialCollab: true),
        overrides: collaborationOverrides(collaboration: collaboration, team: sampleTeam()),
      );

      // LeadGoalSheet: pick Chinese and verify Chinese prompt is sent.
      await tester.tap(find.byKey(CollaborationBoardView.leadGoalButtonKey));
      await settleCollaboration(tester);
      await tester.enterText(find.byKey(LeadGoalSheet.goalFieldKey), '修复工作区默认路径');
      await tester.tap(find.byKey(LeadGoalSheet.languageOptionKey('zh')));
      await settleCollaboration(tester);
      await tester.tap(find.byKey(LeadGoalSheet.submitButtonKey));
      await settleCollaboration(tester);

      expect(collaboration.sentLeadGoals, hasLength(1));
      expect(collaboration.sentLeadGoals.single.text, contains('请将以下协作目标拆解为子任务'));
      expect(collaboration.sentLeadGoals.single.text, contains('目标：\n修复工作区默认路径'));

      // CreateCollaborationTaskSheet: defaults to saved zh, can switch to en.
      await tester.tap(find.byKey(CollaborationBoardView.newTaskButtonKey));
      await settleCollaboration(tester);
      await tester.enterText(find.byKey(CreateCollaborationTaskSheet.titleFieldKey), 'Check tests');
      await tester.tap(find.byKey(CreateCollaborationTaskSheet.languageOptionKey('en')));
      await settleCollaboration(tester);
      await tester.tap(find.byKey(CreateCollaborationTaskSheet.submitButtonKey));
      await settleCollaboration(tester);

      expect(collaboration.createdTasks, hasLength(1));
      expect(collaboration.createdTasks.single.language, 'en');
    });
  });
}

class _GatedCollaborationBackend extends FakeCollaborationBackend {
  _GatedCollaborationBackend(this._pendingBoard);

  final Future<CollaborationBoard?> _pendingBoard;

  @override
  Future<CollaborationBoard?> board(String leadId) {
    boardCalls.add(leadId);
    return _pendingBoard;
  }
}
