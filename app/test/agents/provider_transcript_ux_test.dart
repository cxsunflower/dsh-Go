// Comprehensive transcript UX tests covering both `AgentConversationView` and
// `CollaborationMemberPage` plus `ProviderTranscriptListView` /
// `ProviderTranscriptItemView`:
// - Initial latest (>= 15 rows)
// - Reading position restore per host identity + conversation/task on revisit & Chat/CLI switching
// - Follow while pinned: appends, same-ID text growth, 256-item sliding window & full replacement
// - Preserve visible anchor + offset while reading older items across 256-item sliding window,
//   same-ID growth, same-length edit, and unchanged polls
// - Jump-to-bottom control & new-output indicator clearing on tap or returning to bottom
// - Avoid following user while actively scrolling
// - Parent rebuild & host/identity switch isolation
// - Collapsible tool & tool-result rows with per-owner+conversation+item expansion retention,
//   visible error reasons, full output page, assistant copy, markdown code, reasoning semantics
// - Narrow 274dp and 320dp large-text (1.3x) layout safety

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/collaboration_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/provider_transcript_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/terminal_state.dart';
import 'package:dsh_app/ui/agents/agent_conversation_view.dart';
import 'package:dsh_app/ui/agents/collaboration_member_page.dart';
import 'package:dsh_app/ui/agents/provider_transcript_widgets.dart';
import 'package:dsh_app/ui/chat/output_page.dart';
import 'package:dsh_app/ui/chat/render/code_block.dart';
import 'package:dsh_app/ui/common/side_insets.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/test_fonts.dart' show withTestFonts;
import 'collaboration_acceptance_support.dart';

class _MutableHostController extends ActiveHostController {
  _MutableHostController(this._initial);

  final HostRef _initial;

  @override
  HostRef build() => _initial;

  void switchHost(HostRef next) => state = next;
}

class _IdentityNotifier extends Notifier<ReadListIdentity?> {
  _IdentityNotifier(this._initial);

  final ReadListIdentity? _initial;

  @override
  ReadListIdentity? build() => _initial;

  void setIdentity(ReadListIdentity? next) => state = next;
}

class _FakeAgentBackend implements AgentConversationBackend {
  _FakeAgentBackend({
    required this.agents,
    required this.transcripts,
  });

  final List<AgentConversationAgent> agents;
  final Map<String, List<CollaborationItem>> transcripts;
  int transcriptCalls = 0;

  @override
  Future<List<AgentConversationAgent>?> catalog() async => agents;

  @override
  Future<bool> supportsManagement() async => false;

  @override
  Future<AgentConversationPage> history(AgentHistoryQuery query) async =>
      const AgentConversationPage(conversations: []);

  @override
  Future<AgentConversation> create({
    required String requestId,
    required String agent,
    String? cwd,
    String? workspaceId,
    String? model,
    String surface = 'chat',
    String? prompt,
  }) => throw UnimplementedError();

  @override
  Future<AgentConversation> resume(
    String id, {
    required String requestId,
    String surface = 'chat',
    bool restart = false,
  }) => throw UnimplementedError();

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
  Future<List<CollaborationItem>> transcript(String id) async {
    transcriptCalls++;
    final source = transcripts[id] ?? const <CollaborationItem>[];
    // Always return fresh CollaborationItem instances (just like JSON decoding
    // on real host polls) to exercise value equality instead of identity.
    return [
      for (final item in source)
        CollaborationItem(id: item.id, kind: item.kind, title: item.title, text: item.text),
    ];
  }
}

class _CloningCollaborationBackend extends FakeCollaborationBackend {
  _CloningCollaborationBackend({super.board, super.transcripts});

  @override
  Future<List<CollaborationItem>> transcript(String leadId, String taskId) async {
    final items = await super.transcript(leadId, taskId);
    return [
      for (final item in items)
        CollaborationItem(id: item.id, kind: item.kind, title: item.title, text: item.text),
    ];
  }
}

const _codexAgent = AgentConversationAgent(
  id: 'codex',
  models: ['gpt-5.3-codex'],
  model: 'gpt-5.3-codex',
  chat: true,
  cli: true,
);

List<CollaborationItem> _makeRows(int count, {int start = 0}) => [
  for (var i = start; i < start + count; i++)
    CollaborationItem(
      id: 'row-$i',
      kind: i.isEven ? 'user' : 'assistant',
      title: '',
      text: 'Entry #$i — enough multi-line text content so each item occupies substantial vertical height in the transcript list.',
    ),
];

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump();
  }
  await tester.pump(const Duration(milliseconds: 120));
  for (var i = 0; i < 4; i++) {
    await tester.pump();
  }
}

Future<ProviderContainer> _pumpApp(
  WidgetTester tester, {
  required Widget home,
  required List<Override> overrides,
  Size logicalSize = const Size(390, 760),
  double textScale = 1.0,
  Locale locale = AppLocale.en,
  Brightness brightness = Brightness.light,
}) async {
  tester.view.devicePixelRatio = 2;
  tester.view.physicalSize = logicalSize * 2;
  tester.view.padding = const FakeViewPadding(top: 48, bottom: 32);
  tester.view.viewPadding = const FakeViewPadding(top: 48, bottom: 32);
  addTearDown(tester.view.reset);

  final previousLocale = AppLocale.current;
  AppLocale.use(locale);
  addTearDown(() => AppLocale.use(previousLocale));

  await tester.pumpWidget(
    ProviderScope(
      key: UniqueKey(),
      overrides: overrides,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: withTestFonts(buildLightTheme(accent: AppAccent.mist)),
        darkTheme: withTestFonts(buildDarkTheme(accent: AppAccent.mist)),
        themeMode: brightness == Brightness.dark ? ThemeMode.dark : ThemeMode.light,
        locale: locale,
        supportedLocales: AppLocale.supported,
        localizationsDelegates: L10n.localizationsDelegates,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            disableAnimations: true,
            textScaler: TextScaler.linear(textScale),
          ),
          child: MirroredSideInsets(child: child!),
        ),
        home: home,
      ),
    ),
  );
  await _settle(tester);
  return ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
}

class _AgentHost extends ConsumerWidget {
  const _AgentHost({this.rebuildTick});

  final ValueNotifier<int>? rebuildTick;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tab = ref.watch(agentWorkbenchProvider).activeTab;
    if (tab == null) return const Scaffold(body: SizedBox.shrink());
    Widget view = AgentConversationView(key: ValueKey('agent-conv-${tab.key}'), tab: tab);
    if (rebuildTick != null) {
      view = ValueListenableBuilder<int>(
        valueListenable: rebuildTick!,
        builder: (_, _, _) => AgentConversationView(key: ValueKey('agent-conv-${tab.key}'), tab: tab),
      );
    }
    return view;
  }
}

String _firstVisibleItemId(WidgetTester tester, String prefix, List<CollaborationItem> items) {
  String? bestId;
  double? bestY;
  for (final item in items) {
    final finder = find.byKey(ValueKey<String>('$prefix${item.id}'));
    if (finder.evaluate().isEmpty) continue;
    final top = tester.getTopLeft(finder).dy;
    final bottom = tester.getBottomLeft(finder).dy;
    if (bottom <= 0) continue;
    if (bestY == null || top < bestY) {
      bestY = top;
      bestId = item.id;
    }
  }
  expect(bestId, isNotNull, reason: 'Expected at least one visible item with prefix $prefix');
  return bestId!;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    CollaborationTranscriptController.pollInterval = const Duration(hours: 1);
  });

  tearDown(() {
    CollaborationTranscriptController.pollInterval = const Duration(seconds: 2);
  });

  group('AgentConversationView transcript UX', () {
    testWidgets('opens at latest (>=15 rows), follows appends, same-ID text growth, and 256-item window while pinned', (
      tester,
    ) async {
      final initial = _makeRows(20);
      final backend = _FakeAgentBackend(agents: const [_codexAgent], transcripts: {'conv-live': initial});
      final terminal = fakeCollaborationTerminalBackend(screensByTerminalId: const {'pty-live': 'codex>\r\n'});

      final container = await _pumpApp(
        tester,
        home: const _AgentHost(),
        overrides: [
          activeHostProvider.overrideWith(() => _MutableHostController(HostRef.local)),
          operatingSystemProvider.overrideWithValue('android'),
          agentConversationBackendProvider.overrideWithValue(backend),
          terminalBackendProvider.overrideWith((ref, _) => terminal),
        ],
      );

      container.read(agentWorkbenchProvider.notifier).open(
        AgentConversation(
          id: 'conv-live',
          agent: 'codex',
          title: 'Live transcript',
          cwd: '/repo/app',
          status: 'running',
          updatedAt: DateTime.utc(2026, 11, 30, 10, 0),
          ownerSessionId: 'owner-live',
          terminalId: 'pty-live',
          canResume: true,
        ),
      );
      await _settle(tester);

      // 1. Opens at latest item (row-19), oldest (row-0) is above viewport, jump button hidden.
      expect(find.byKey(const ValueKey<String>('agent-conv-item-row-19')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('agent-conv-item-row-0')), findsNothing);
      expect(find.byKey(ProviderTranscriptListView.jumpToBottomKey), findsNothing);

      // 2. Same-ID text growth on row-19 keeps bottom pinned so trailing marker stays visible.
      final grownText = '${initial.last.text}\n${[for (var l = 0; l < 18; l++) 'Growth line $l'].join('\n')}\nTAIL_GROWTH_MARKER';
      backend.transcripts['conv-live'] = [
        ...initial.sublist(0, initial.length - 1),
        CollaborationItem(id: 'row-19', kind: 'assistant', title: '', text: grownText),
      ];
      await tester.pump(const Duration(seconds: 2));
      await _settle(tester);
      expect(find.textContaining('TAIL_GROWTH_MARKER', findRichText: true), findsOneWidget);
      expect(find.byKey(ProviderTranscriptListView.jumpToBottomKey), findsNothing);

      // 2b. Same-ID text shrink on row-19 keeps bottom pinned with no trailing gap.
      backend.transcripts['conv-live'] = [
        ...initial.sublist(0, initial.length - 1),
        const CollaborationItem(id: 'row-19', kind: 'assistant', title: '', text: 'SHRUNK_TAIL_MARKER'),
      ];
      await tester.pump(const Duration(seconds: 2));
      await _settle(tester);
      expect(find.textContaining('SHRUNK_TAIL_MARKER', findRichText: true), findsOneWidget);
      expect(find.byKey(ProviderTranscriptListView.jumpToBottomKey), findsNothing);
      final pinnedPos = tester.state<ScrollableState>(find.byType(Scrollable).first).position;
      expect(pinnedPos.pixels, closeTo(pinnedPos.maxScrollExtent, 1.0));

      // Pinned reading memory retains no fingerprint or transcript body.
      final pinnedSaved = container
          .read(providerTranscriptViewMemoryProvider)
          .readingPosition((ownerKey: 'local:local', conversationKey: 'conv:conv-live'));
      expect(pinnedSaved?.pinned, isTrue);
      expect(pinnedSaved?.fingerprint, isNull);

      // 3. Constant 256-item sliding window while pinned follows to the newest item.
      backend.transcripts['conv-live'] = _makeRows(256, start: 0);
      await tester.pump(const Duration(seconds: 2));
      await _settle(tester);
      expect(find.byKey(const ValueKey<String>('agent-conv-item-row-255')), findsOneWidget);

      backend.transcripts['conv-live'] = _makeRows(256, start: 10);
      await tester.pump(const Duration(seconds: 2));
      await _settle(tester);
      expect(find.byKey(const ValueKey<String>('agent-conv-item-row-265')), findsOneWidget);

      // 4. Full 256-item replacement (all IDs replaced) while pinned still lands on latest.
      backend.transcripts['conv-live'] = _makeRows(256, start: 500);
      await tester.pump(const Duration(seconds: 2));
      await _settle(tester);
      expect(find.byKey(const ValueKey<String>('agent-conv-item-row-755')), findsOneWidget);
      expect(find.byKey(ProviderTranscriptListView.jumpToBottomKey), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'preserves anchor+offset on 256-item sliding window, ignores unchanged polls, detects same-length edit, and clears new-output indicator on tap and manual return',
      (tester) async {
        final window1 = _makeRows(256, start: 0);
        final backend = _FakeAgentBackend(agents: const [_codexAgent], transcripts: {'conv-win': window1});
        final terminal = fakeCollaborationTerminalBackend(screensByTerminalId: const {'pty-win': 'codex>\r\n'});
        final rebuildTick = ValueNotifier<int>(0);
        addTearDown(rebuildTick.dispose);

        final container = await _pumpApp(
          tester,
          home: _AgentHost(rebuildTick: rebuildTick),
          overrides: [
            activeHostProvider.overrideWith(() => _MutableHostController(HostRef.local)),
            operatingSystemProvider.overrideWithValue('android'),
            agentConversationBackendProvider.overrideWithValue(backend),
            terminalBackendProvider.overrideWith((ref, _) => terminal),
          ],
        );

        container.read(agentWorkbenchProvider.notifier).open(
          AgentConversation(
            id: 'conv-win',
            agent: 'codex',
            title: 'Sliding window',
            cwd: '/repo/app',
            status: 'running',
            updatedAt: DateTime.utc(2026, 11, 30, 10, 5),
            ownerSessionId: 'owner-win',
            terminalId: 'pty-win',
            canResume: true,
          ),
        );
        await _settle(tester);

        // Scroll up to read older items.
        final listFinder = find.byKey(AgentConversationView.transcriptListKey('codex'));
        await tester.drag(listFinder, const Offset(0, 800));
        await _settle(tester);
        await tester.drag(listFinder, const Offset(0, 800));
        await _settle(tester);

        expect(find.byKey(ProviderTranscriptListView.jumpToBottomKey), findsOneWidget);
        expect(find.byIcon(AppIcons.scrollToBottom), findsOneWidget);
        expect(find.byKey(ProviderTranscriptListView.newOutputIndicatorKey), findsNothing);

        final anchorId = _firstVisibleItemId(tester, 'agent-conv-item-', window1);
        final anchorTop = tester.getTopLeft(find.byKey(ValueKey<String>('agent-conv-item-$anchorId'))).dy;

        // Unchanged poll + parent rebuild: zero jump and no false new-output indicator.
        final callsBefore = backend.transcriptCalls;
        await tester.pump(const Duration(seconds: 2));
        await _settle(tester);
        expect(backend.transcriptCalls, greaterThan(callsBefore));
        expect(tester.getTopLeft(find.byKey(ValueKey<String>('agent-conv-item-$anchorId'))).dy, closeTo(anchorTop, 0.5));
        expect(find.byKey(ProviderTranscriptListView.newOutputIndicatorKey), findsNothing);

        rebuildTick.value++;
        await _settle(tester);
        expect(tester.getTopLeft(find.byKey(ValueKey<String>('agent-conv-item-$anchorId'))).dy, closeTo(anchorTop, 0.5));
        expect(find.byKey(ProviderTranscriptListView.newOutputIndicatorKey), findsNothing);

        // 256-item sliding window (drop 8 from start, add 8 at end): anchor+offset preserved, new-output dot shown.
        final window2 = _makeRows(256, start: 8);
        backend.transcripts['conv-win'] = window2;
        await tester.pump(const Duration(seconds: 2));
        await _settle(tester);
        expect(find.byKey(ValueKey<String>('agent-conv-item-$anchorId')), findsOneWidget);
        expect(tester.getTopLeft(find.byKey(ValueKey<String>('agent-conv-item-$anchorId'))).dy, closeTo(anchorTop, 1.5));
        expect(find.byKey(ProviderTranscriptListView.newOutputIndicatorKey), findsOneWidget);

        // Tap jump-to-bottom -> jumps to row-263 and clears indicator + hides control.
        await tester.tap(find.byKey(ProviderTranscriptListView.jumpToBottomKey));
        await _settle(tester);
        expect(find.byKey(const ValueKey<String>('agent-conv-item-row-263')), findsOneWidget);
        expect(find.byKey(ProviderTranscriptListView.jumpToBottomKey), findsNothing);
        expect(find.byKey(ProviderTranscriptListView.newOutputIndicatorKey), findsNothing);

        // Scroll up again and test same-length edit on the last item (identical ID, count, and character length).
        await tester.drag(listFinder, const Offset(0, 700));
        await _settle(tester);
        final anchor2 = _firstVisibleItemId(tester, 'agent-conv-item-', window2);
        final anchor2Top = tester.getTopLeft(find.byKey(ValueKey<String>('agent-conv-item-$anchor2'))).dy;
        expect(find.byKey(ProviderTranscriptListView.newOutputIndicatorKey), findsNothing);

        final editedLast = window2.last.text.replaceFirst('Entry', 'Reply');
        expect(editedLast.length, window2.last.text.length);
        backend.transcripts['conv-win'] = [
          ...window2.sublist(0, window2.length - 1),
          CollaborationItem(id: window2.last.id, kind: window2.last.kind, title: window2.last.title, text: editedLast),
        ];
        await tester.pump(const Duration(seconds: 2));
        await _settle(tester);
        expect(tester.getTopLeft(find.byKey(ValueKey<String>('agent-conv-item-$anchor2'))).dy, closeTo(anchor2Top, 1.5));
        expect(find.byKey(ProviderTranscriptListView.newOutputIndicatorKey), findsOneWidget);

        // Manually scroll back to bottom -> clears new-output indicator and hides jump button.
        await tester.drag(listFinder, const Offset(0, -1400));
        await _settle(tester);
        expect(find.byKey(const ValueKey<String>('agent-conv-item-row-263')), findsOneWidget);
        expect(find.byKey(ProviderTranscriptListView.jumpToBottomKey), findsNothing);
        expect(find.byKey(ProviderTranscriptListView.newOutputIndicatorKey), findsNothing);

        // Full 256-item replacement while scrolled up keeps user away from bottom and shows indicator.
        await tester.drag(listFinder, const Offset(0, 700));
        await _settle(tester);
        backend.transcripts['conv-win'] = _makeRows(256, start: 600);
        await tester.pump(const Duration(seconds: 2));
        await _settle(tester);
        expect(find.byKey(ProviderTranscriptListView.jumpToBottomKey), findsOneWidget);
        expect(find.byKey(ProviderTranscriptListView.newOutputIndicatorKey), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('agent-conv-item-row-855')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('avoids following user while actively scrolling/holding the list', (tester) async {
      final rows = _makeRows(20);
      final backend = _FakeAgentBackend(agents: const [_codexAgent], transcripts: {'conv-hold': rows});
      final terminal = fakeCollaborationTerminalBackend(screensByTerminalId: const {'pty-hold': 'codex>\r\n'});

      final container = await _pumpApp(
        tester,
        home: const _AgentHost(),
        overrides: [
          activeHostProvider.overrideWith(() => _MutableHostController(HostRef.local)),
          operatingSystemProvider.overrideWithValue('android'),
          agentConversationBackendProvider.overrideWithValue(backend),
          terminalBackendProvider.overrideWith((ref, _) => terminal),
        ],
      );

      container.read(agentWorkbenchProvider.notifier).open(
        AgentConversation(
          id: 'conv-hold',
          agent: 'codex',
          title: 'Active scroll',
          cwd: '/repo/app',
          status: 'running',
          updatedAt: DateTime.utc(2026, 11, 30, 10, 10),
          ownerSessionId: 'owner-hold',
          terminalId: 'pty-hold',
          canResume: true,
        ),
      );
      await _settle(tester);

      final listFinder = find.byKey(AgentConversationView.transcriptListKey('codex'));
      final center = tester.getCenter(listFinder);
      // Finger holds and drags slightly up while a new poll arrives.
      final gesture = await tester.startGesture(center);
      await gesture.moveBy(const Offset(0, 320));
      await tester.pump();

      final heldRow19Before = find.byKey(const ValueKey<String>('agent-conv-item-row-19')).evaluate().isNotEmpty
          ? tester.getTopLeft(find.byKey(const ValueKey<String>('agent-conv-item-row-19'))).dy
          : null;

      backend.transcripts['conv-hold'] = [
        ...rows,
        for (var i = 20; i < 25; i++)
          CollaborationItem(
            id: 'row-$i',
            kind: 'assistant',
            title: '',
            text: 'Fresh live output #$i arriving mid-drag.',
          ),
      ];
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();

      // Must NOT jump to row-24 while the user's finger is dragging!
      expect(find.byKey(const ValueKey<String>('agent-conv-item-row-24')), findsNothing);
      if (heldRow19Before != null) {
        expect(
          tester.getTopLeft(find.byKey(const ValueKey<String>('agent-conv-item-row-19'))).dy,
          closeTo(heldRow19Before, 2.0),
        );
      }

      await gesture.up();
      await _settle(tester);

      // Still unpinned with new-output indicator after releasing an upward drag.
      expect(find.byKey(const ValueKey<String>('agent-conv-item-row-24')), findsNothing);
      expect(find.byKey(ProviderTranscriptListView.jumpToBottomKey), findsOneWidget);
      expect(find.byKey(ProviderTranscriptListView.newOutputIndicatorKey), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'restores reading position and collapsed/expanded tool details across Chat/CLI switching and isolates per host identity',
      (tester) async {
        final items = [
          ..._makeRows(14),
          const CollaborationItem(
            id: 'tool-1',
            kind: 'tool',
            title: 'apply_patch',
            text: 'lib/auth.dart\n+guard double submit\n-old path',
          ),
          const CollaborationItem(
            id: 'res-1',
            kind: 'tool-result',
            title: 'apply_patch',
            text: 'Failed: exit code 1\nconflict at line 42',
          ),
          const CollaborationItem(
            id: 'err-1',
            kind: 'error',
            title: 'rate_limit',
            text: '429 usage limit hit',
          ),
          ..._makeRows(8, start: 20),
        ];

        final identityProvider = NotifierProvider<_IdentityNotifier, ReadListIdentity?>(
          () => _IdentityNotifier(const ReadListIdentity('id-alpha')),
        );
        final backend = _FakeAgentBackend(agents: const [_codexAgent], transcripts: {'conv-mode': items});
        final terminal = fakeCollaborationTerminalBackend(screensByTerminalId: const {'pty-mode': 'codex>\r\n'});

        final container = await _pumpApp(
          tester,
          home: const _AgentHost(),
          overrides: [
            activeHostProvider.overrideWith(() => _MutableHostController(HostRef.local)),
            readListIdentityProvider.overrideWith((ref) => ref.watch(identityProvider)),
            operatingSystemProvider.overrideWithValue('android'),
            agentConversationBackendProvider.overrideWithValue(backend),
            terminalBackendProvider.overrideWith((ref, _) => terminal),
          ],
        );

        container.read(agentWorkbenchProvider.notifier).open(
          AgentConversation(
            id: 'conv-mode',
            agent: 'codex',
            title: 'Mode switch',
            cwd: '/repo/app',
            status: 'running',
            updatedAt: DateTime.utc(2026, 11, 30, 10, 15),
            ownerSessionId: 'owner-mode',
            terminalId: 'pty-mode',
            canResume: true,
          ),
        );
        await _settle(tester);

        // Scroll up until tool-1, res-1, and err-1 are in view.
        final listFinder = find.byKey(AgentConversationView.transcriptListKey('codex'));
        for (var i = 0; i < 6 && find.byKey(ProviderTranscriptItemView.toolToggleKey('tool-1')).evaluate().isEmpty; i++) {
          await tester.drag(listFinder, const Offset(0, 350));
          await _settle(tester);
        }

        // Tool and tool-result start collapsed to one-line summaries; error reason remains visible.
        expect(find.byKey(ProviderTranscriptItemView.toolToggleKey('tool-1')), findsOneWidget);
        expect(find.byKey(ProviderTranscriptItemView.toolBodyKey('tool-1')), findsNothing);
        expect(find.textContaining('conflict at line 42'), findsNothing);
        expect(find.textContaining('Failed: exit code 1'), findsOneWidget);
        expect(find.byKey(ProviderTranscriptItemView.toolResultToggleKey('res-1')), findsOneWidget);
        expect(find.byKey(ProviderTranscriptItemView.toolResultBodyKey('res-1')), findsNothing);
        expect(find.text('429 usage limit hit'), findsOneWidget);

        // Expand both tool and tool-result details.
        await tester.tap(find.byKey(ProviderTranscriptItemView.toolToggleKey('tool-1')));
        await _settle(tester);
        await tester.tap(find.byKey(ProviderTranscriptItemView.toolResultToggleKey('res-1')));
        await _settle(tester);
        expect(find.byKey(ProviderTranscriptItemView.toolBodyKey('tool-1')), findsOneWidget);
        expect(find.byKey(ProviderTranscriptItemView.toolResultBodyKey('res-1')), findsOneWidget);
        expect(find.textContaining('conflict at line 42'), findsOneWidget);

        final anchorBeforeCli = _firstVisibleItemId(tester, 'agent-conv-item-', items);
        final anchorTopBeforeCli = tester.getTopLeft(find.byKey(ValueKey<String>('agent-conv-item-$anchorBeforeCli'))).dy;

        // Switch Chat -> CLI -> Chat: restores both reading position and expanded details!
        await tester.tap(find.byKey(AgentConversationView.surfaceCliKey));
        await _settle(tester);
        expect(find.byKey(const ValueKey('collab-terminal-shell')), findsOneWidget);

        // Reading memory stores only compact O(1) tail fingerprint metadata, never full bodies.
        final savedBeforeRevisit = container
            .read(providerTranscriptViewMemoryProvider)
            .readingPosition((ownerKey: 'local:local:id-alpha', conversationKey: 'conv:conv-mode'));
        expect(savedBeforeRevisit?.pinned, isFalse);
        expect(savedBeforeRevisit?.fingerprint?.count, items.length);
        expect(savedBeforeRevisit?.fingerprint?.lastId, items.last.id);
        expect(savedBeforeRevisit?.fingerprint?.lastKind, items.last.kind);
        expect(savedBeforeRevisit?.fingerprint?.lastTextLength, items.last.text.length);
        expect(savedBeforeRevisit?.fingerprint?.lastTextHash, items.last.text.hashCode);
        expect(savedBeforeRevisit?.fingerprint?.lastTitleHash, items.last.title.hashCode);

        await tester.tap(find.byKey(AgentConversationView.surfaceChatKey));
        await _settle(tester);
        expect(find.byKey(ValueKey<String>('agent-conv-item-$anchorBeforeCli')), findsOneWidget);
        expect(
          tester.getTopLeft(find.byKey(ValueKey<String>('agent-conv-item-$anchorBeforeCli'))).dy,
          closeTo(anchorTopBeforeCli, 2.0),
        );
        expect(find.byKey(ProviderTranscriptItemView.toolBodyKey('tool-1')), findsOneWidget);
        expect(find.byKey(ProviderTranscriptItemView.toolResultBodyKey('res-1')), findsOneWidget);
        expect(find.byKey(ProviderTranscriptListView.newOutputIndicatorKey), findsNothing);

        // Same-length tail edit while on CLI: returning to Chat detects the change via
        // lastTextHash in the compact tail fingerprint while preserving the reading anchor.
        await tester.tap(find.byKey(AgentConversationView.surfaceCliKey));
        await _settle(tester);
        final sameLenTail = items.last.text.replaceFirst('Entry', 'Reply');
        expect(sameLenTail.length, items.last.text.length);
        backend.transcripts['conv-mode'] = [
          ...items.sublist(0, items.length - 1),
          CollaborationItem(id: items.last.id, kind: items.last.kind, title: items.last.title, text: sameLenTail),
        ];
        await tester.tap(find.byKey(AgentConversationView.surfaceChatKey));
        await _settle(tester);
        expect(find.byKey(ValueKey<String>('agent-conv-item-$anchorBeforeCli')), findsOneWidget);
        expect(
          tester.getTopLeft(find.byKey(ValueKey<String>('agent-conv-item-$anchorBeforeCli'))).dy,
          closeTo(anchorTopBeforeCli, 2.0),
        );
        expect(find.byKey(ProviderTranscriptListView.newOutputIndicatorKey), findsOneWidget);

        // Changing host identity on the same HostRef isolates both scroll position and expansion!
        container.read(identityProvider.notifier).setIdentity(const ReadListIdentity('id-beta'));
        await _settle(tester);
        container.read(agentWorkbenchProvider.notifier).open(
          AgentConversation(
            id: 'conv-mode',
            agent: 'codex',
            title: 'Mode switch',
            cwd: '/repo/app',
            status: 'running',
            updatedAt: DateTime.utc(2026, 11, 30, 10, 15),
            ownerSessionId: 'owner-mode',
            terminalId: 'pty-mode',
            canResume: true,
          ),
        );
        await _settle(tester);
        expect(find.byKey(const ValueKey<String>('agent-conv-item-row-27')), findsOneWidget);

        // Scroll back to tool-1 on id-beta: it must be collapsed by default (not leaked from id-alpha).
        for (var i = 0; i < 6 && find.byKey(ProviderTranscriptItemView.toolToggleKey('tool-1')).evaluate().isEmpty; i++) {
          await tester.drag(listFinder, const Offset(0, 350));
          await _settle(tester);
        }
        expect(find.byKey(ProviderTranscriptItemView.toolBodyKey('tool-1')), findsNothing);
        expect(find.byKey(ProviderTranscriptItemView.toolResultBodyKey('res-1')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('CollaborationMemberPage transcript UX', () {
    testWidgets(
      'opens at latest, preserves anchor across 256-item replacement & same-length edit, restores position & tool expansion across mode switch, revisit, and host switch',
      (tester) async {
        const task = CollaborationTask(
          id: 'task-ux-1',
          title: 'Member transcript UX',
          description: 'Verify member transcript scrolling and collapse retention',
          agent: 'claude',
          status: 'running',
          write: true,
          terminalId: 'pty-member-ux',
        );
        final baseItems = [
          ..._makeRows(14),
          const CollaborationItem(
            id: 'mt-1',
            kind: 'tool',
            title: 'Read',
            text: 'lib/app.dart\nline 2 detail',
          ),
          const CollaborationItem(
            id: 'mtr-1',
            kind: 'tool-result',
            title: 'Read',
            text: '120 lines read\ndetail line 2',
          ),
          ..._makeRows(6, start: 20),
        ];

        final collab = _CloningCollaborationBackend(
          board: const CollaborationBoard(agents: ['dsh', 'claude'], tasks: [task]),
          transcripts: {task.id: baseItems},
        );
        final terminal = fakeCollaborationTerminalBackend(
          screensByTerminalId: const {'pty-member-ux': 'claude>\r\n'},
        );
        final navKey = GlobalKey<NavigatorState>();

        final container = await _pumpApp(
          tester,
          home: Navigator(
            key: navKey,
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (context) => Scaffold(
                body: Center(
                  child: TextButton(
                    key: const ValueKey<String>('open-member'),
                    onPressed: () => Navigator.of(context).push(
                      CollaborationMemberPage.route(leadId: parentId, task: task),
                    ),
                    child: const Text('Open member'),
                  ),
                ),
              ),
            ),
          ),
          overrides: [
            activeHostProvider.overrideWith(() => _MutableHostController(HostRef.local)),
            collaborationBackendProvider.overrideWithValue(collab),
            terminalBackendProvider.overrideWith((ref, _) => terminal),
          ],
        );

        await tester.tap(find.byKey(const ValueKey<String>('open-member')));
        await _settle(tester);

        // 1. Opens at latest (row-25).
        expect(find.byKey(const ValueKey<String>('collab-item-row-25')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('collab-item-row-0')), findsNothing);
        expect(find.byKey(ProviderTranscriptListView.jumpToBottomKey), findsNothing);

        // 2. Scroll up to mt-1 / mtr-1, verify collapsed by default, then expand mt-1.
        final listFinder = find.byKey(const ValueKey<String>('collab-member-transcript-claude'));
        for (var i = 0; i < 6 && find.byKey(ProviderTranscriptItemView.toolToggleKey('mt-1')).evaluate().isEmpty; i++) {
          await tester.drag(listFinder, const Offset(0, 350));
          await _settle(tester);
        }
        expect(find.byKey(ProviderTranscriptItemView.toolToggleKey('mt-1')), findsOneWidget);
        expect(find.byKey(ProviderTranscriptItemView.toolBodyKey('mt-1')), findsNothing);
        expect(find.byKey(ProviderTranscriptItemView.toolResultToggleKey('mtr-1')), findsOneWidget);
        expect(find.byKey(ProviderTranscriptItemView.toolResultBodyKey('mtr-1')), findsNothing);

        await tester.tap(find.byKey(ProviderTranscriptItemView.toolToggleKey('mt-1')));
        await _settle(tester);
        expect(find.byKey(ProviderTranscriptItemView.toolBodyKey('mt-1')), findsOneWidget);

        final anchorBeforeSwitch = _firstVisibleItemId(tester, 'collab-item-', baseItems);
        final anchorTopBeforeSwitch = tester.getTopLeft(find.byKey(ValueKey<String>('collab-item-$anchorBeforeSwitch'))).dy;

        // 3. Switch Transcript -> Terminal -> Transcript: restores position & mt-1 expansion.
        await tester.tap(find.byKey(const ValueKey('collab-member-mode-terminal')));
        await _settle(tester);
        expect(find.byKey(const ValueKey('collab-terminal-shell')), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('collab-member-mode-transcript')));
        await _settle(tester);
        expect(find.byKey(ValueKey<String>('collab-item-$anchorBeforeSwitch')), findsOneWidget);
        expect(
          tester.getTopLeft(find.byKey(ValueKey<String>('collab-item-$anchorBeforeSwitch'))).dy,
          closeTo(anchorTopBeforeSwitch, 2.0),
        );
        expect(find.byKey(ProviderTranscriptItemView.toolBodyKey('mt-1')), findsOneWidget);

        // 4. Unchanged refresh does not jump or light up new-output indicator.
        await container.read(collaborationTranscriptProvider((leadId: parentId, taskId: task.id)).notifier).refresh();
        await _settle(tester);
        expect(
          tester.getTopLeft(find.byKey(ValueKey<String>('collab-item-$anchorBeforeSwitch'))).dy,
          closeTo(anchorTopBeforeSwitch, 1.5),
        );
        expect(find.byKey(ProviderTranscriptListView.newOutputIndicatorKey), findsNothing);

        // 5. Same-length edit shows new-output indicator without moving anchor.
        final edited = baseItems.last.text.replaceFirst('Entry', 'Reply');
        expect(edited.length, baseItems.last.text.length);
        collab.transcripts[task.id] = [
          ...baseItems.sublist(0, baseItems.length - 1),
          CollaborationItem(id: baseItems.last.id, kind: baseItems.last.kind, title: baseItems.last.title, text: edited),
        ];
        await container.read(collaborationTranscriptProvider((leadId: parentId, taskId: task.id)).notifier).refresh();
        await _settle(tester);
        expect(
          tester.getTopLeft(find.byKey(ValueKey<String>('collab-item-$anchorBeforeSwitch'))).dy,
          closeTo(anchorTopBeforeSwitch, 1.5),
        );
        expect(find.byKey(ProviderTranscriptListView.newOutputIndicatorKey), findsOneWidget);

        // 6. Pop & revisit CollaborationMemberPage: restores reading position, indicator, and mt-1 expansion!
        await tester.tap(find.byKey(const ValueKey('collab-member-back')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey<String>('open-member')));
        await tester.pumpAndSettle();
        await _settle(tester);
        expect(find.byKey(ValueKey<String>('collab-item-$anchorBeforeSwitch')), findsOneWidget);
        expect(
          tester.getTopLeft(find.byKey(ValueKey<String>('collab-item-$anchorBeforeSwitch'))).dy,
          closeTo(anchorTopBeforeSwitch, 2.0),
        );
        expect(find.byKey(ProviderTranscriptItemView.toolBodyKey('mt-1')), findsOneWidget);
        expect(find.byKey(ProviderTranscriptListView.newOutputIndicatorKey), findsOneWidget);

        // 7. Tap jump-to-bottom clears indicator; 256-item replacement while pinned follows to newest.
        await tester.tap(find.byKey(ProviderTranscriptListView.jumpToBottomKey));
        await _settle(tester);
        expect(find.byKey(ProviderTranscriptListView.newOutputIndicatorKey), findsNothing);

        collab.transcripts[task.id] = _makeRows(256, start: 100);
        await container.read(collaborationTranscriptProvider((leadId: parentId, taskId: task.id)).notifier).refresh();
        await _settle(tester);
        expect(find.byKey(const ValueKey<String>('collab-item-row-355')), findsOneWidget);

        // 8. Host switch resets to initial latest for the new host (and isolates expanded state).
        await tester.drag(listFinder, const Offset(0, 700));
        await _settle(tester);
        expect(find.byKey(const ValueKey<String>('collab-item-row-355')), findsNothing);
        (container.read(activeHostProvider.notifier) as _MutableHostController).switchHost(const HostRef.ssh('host-2'));
        await _settle(tester);
        expect(find.byKey(const ValueKey<String>('collab-item-row-355')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Full output page, assistant copy/markdown/reasoning, and 274dp & 320dp large-text layouts', () {
    testWidgets('expanding long tool output opens native OutputPage, while assistant copy/code/reasoning stay intact', (
      tester,
    ) async {
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

      final longOutput = [for (var i = 1; i <= 240; i++) 'output line $i: verified artifact check'].join('\n');
      const codeSnippet = "print('ok');";
      const assistantText = 'Checked:\n\n```dart\n$codeSnippet\n```';
      final items = [
        const CollaborationItem(id: 'r1', kind: 'reasoning', title: '', text: '**Plan**\nVerify full output page.'),
        CollaborationItem(id: 'tr-long', kind: 'tool-result', title: 'Bash', text: longOutput),
        const CollaborationItem(id: 'a1', kind: 'assistant', title: '', text: assistantText),
      ];
      final backend = _FakeAgentBackend(agents: const [_codexAgent], transcripts: {'conv-full': items});

      final container = await _pumpApp(
        tester,
        home: const _AgentHost(),
        overrides: [
          activeHostProvider.overrideWith(() => _MutableHostController(HostRef.local)),
          operatingSystemProvider.overrideWithValue('android'),
          agentConversationBackendProvider.overrideWithValue(backend),
        ],
      );

      container.read(agentWorkbenchProvider.notifier).open(
        AgentConversation(
          id: 'conv-full',
          agent: 'codex',
          title: 'Full output',
          cwd: '/repo/app',
          status: 'idle',
          updatedAt: DateTime.utc(2026, 11, 30, 10, 20),
          canResume: false,
        ),
      );
      await _settle(tester);

      // Assistant copy & markdown CodeBlock copy still work.
      expect(find.byType(CodeBlock), findsOneWidget);
      await tester.tap(find.descendant(of: find.byType(CodeBlock), matching: find.byTooltip('Copy')));
      await tester.pump();
      final actions = find.byKey(ProviderTranscriptItemView.assistantActionsKey('a1'));
      await tester.tap(find.descendant(of: actions, matching: find.byTooltip('Copy')));
      await tester.pump();
      expect(copied, [codeSnippet, assistantText]);

      // Reasoning starts collapsed and expands on tap.
      expect(find.byKey(ProviderTranscriptItemView.reasoningToggleKey('r1')), findsOneWidget);
      expect(find.byKey(ProviderTranscriptItemView.reasoningBodyKey('r1')), findsNothing);
      await tester.tap(find.byKey(ProviderTranscriptItemView.reasoningToggleKey('r1')));
      await _settle(tester);
      expect(find.byKey(ProviderTranscriptItemView.reasoningBodyKey('r1')), findsOneWidget);

      // Long tool-result starts collapsed, expands into LongTextWell, and View all opens OutputPage.
      expect(find.byKey(ProviderTranscriptItemView.toolResultBodyKey('tr-long')), findsNothing);
      await tester.tap(find.byKey(ProviderTranscriptItemView.toolResultToggleKey('tr-long')));
      await _settle(tester);
      expect(find.byKey(ProviderTranscriptItemView.toolResultBodyKey('tr-long')), findsOneWidget);

      final viewAll = find.text(AppLocale.l10n.chatOutputViewAll);
      expect(viewAll, findsOneWidget);
      await tester.ensureVisible(viewAll);
      await _settle(tester);
      await tester.tap(viewAll);
      await _settle(tester);

      expect(find.byType(OutputPage), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      expect(tester.takeException(), isNull);
    });

    testWidgets('both views render cleanly at 274dp and 320dp with 1.3x large text and jump-to-bottom visible', (
      tester,
    ) async {
      final items = [
        ..._makeRows(15),
        const CollaborationItem(
          id: 'narrow-r',
          kind: 'reasoning',
          title: '',
          text: '**Inspecting layout constraints**\nChecking narrow 274dp and 320dp large-text wrapping.',
        ),
        const CollaborationItem(
          id: 'narrow-t',
          kind: 'tool',
          title: 'multi_replace_file_content',
          text: 'app/lib/ui/agents/provider_transcript_widgets.dart\nline 2',
        ),
        const CollaborationItem(
          id: 'narrow-tr',
          kind: 'tool-result',
          title: 'multi_replace_file_content',
          text: 'Failed: permission denied while writing file\nextra stack trace',
        ),
        const CollaborationItem(
          id: 'narrow-err',
          kind: 'error',
          title: 'rate_limit_exceeded',
          text: 'Too many requests; retry after 30s',
        ),
      ];

      for (final (size, scale) in const [
        (Size(274, 610), 1.3),
        (Size(320, 610), 1.3),
      ]) {
        // 1. AgentConversationView
        final agentBackend = _FakeAgentBackend(agents: const [_codexAgent], transcripts: {'conv-narrow': items});
        final terminal = fakeCollaborationTerminalBackend(screensByTerminalId: const {'pty-narrow': 'codex>\r\n'});
        final container = await _pumpApp(
          tester,
          home: const _AgentHost(),
          logicalSize: size,
          textScale: scale,
          overrides: [
            activeHostProvider.overrideWith(() => _MutableHostController(HostRef.local)),
            operatingSystemProvider.overrideWithValue('android'),
            agentConversationBackendProvider.overrideWithValue(agentBackend),
            terminalBackendProvider.overrideWith((ref, _) => terminal),
          ],
        );
        container.read(agentWorkbenchProvider.notifier).open(
          AgentConversation(
            id: 'conv-narrow',
            agent: 'codex',
            title: 'Narrow layout check',
            cwd: '/repo/app',
            status: 'running',
            updatedAt: DateTime.utc(2026, 11, 30, 10, 30),
            ownerSessionId: 'owner-narrow',
            terminalId: 'pty-narrow',
            canResume: true,
          ),
        );
        await _settle(tester);
        expect(tester.takeException(), isNull);

        // Expand tool + scroll up to show jump-to-bottom control + trigger new output dot.
        await tester.tap(find.byKey(ProviderTranscriptItemView.toolToggleKey('narrow-t')));
        await _settle(tester);
        await tester.drag(find.byKey(AgentConversationView.transcriptListKey('codex')), const Offset(0, 600));
        await _settle(tester);
        agentBackend.transcripts['conv-narrow'] = [
          ...items,
          const CollaborationItem(id: 'narrow-new', kind: 'assistant', title: '', text: 'New output arrives.'),
        ];
        await tester.pump(const Duration(seconds: 2));
        await _settle(tester);
        expect(find.byKey(ProviderTranscriptListView.jumpToBottomKey), findsOneWidget);
        expect(find.byKey(ProviderTranscriptListView.newOutputIndicatorKey), findsOneWidget);
        expect(tester.takeException(), isNull);

        // 2. CollaborationMemberPage
        const task = CollaborationTask(
          id: 'task-narrow',
          title: 'Narrow member check',
          description: '',
          agent: 'claude',
          status: 'running',
          terminalId: 'pty-narrow-member',
        );
        final collabBackend = _CloningCollaborationBackend(
          board: const CollaborationBoard(agents: ['dsh', 'claude'], tasks: [task]),
          transcripts: {task.id: items},
        );
        final memberTerminal = fakeCollaborationTerminalBackend(
          screensByTerminalId: const {'pty-narrow-member': 'claude>\r\n'},
        );
        final memberContainer = await _pumpApp(
          tester,
          home: const CollaborationMemberPage(leadId: parentId, task: task),
          logicalSize: size,
          textScale: scale,
          overrides: [
            activeHostProvider.overrideWith(() => _MutableHostController(HostRef.local)),
            collaborationBackendProvider.overrideWithValue(collabBackend),
            terminalBackendProvider.overrideWith((ref, _) => memberTerminal),
          ],
        );
        expect(tester.takeException(), isNull);
        await tester.drag(find.byKey(const ValueKey<String>('collab-member-transcript-claude')), const Offset(0, 600));
        await _settle(tester);
        collabBackend.transcripts[task.id] = [
          ...items,
          const CollaborationItem(id: 'member-new', kind: 'assistant', title: '', text: 'Member new output.'),
        ];
        await memberContainer
            .read(collaborationTranscriptProvider((leadId: parentId, taskId: task.id)).notifier)
            .refresh();
        await _settle(tester);
        expect(find.byKey(ProviderTranscriptListView.jumpToBottomKey), findsOneWidget);
        expect(find.byKey(ProviderTranscriptListView.newOutputIndicatorKey), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    });
  });
}
