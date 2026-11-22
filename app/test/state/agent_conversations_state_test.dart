import 'dart:async';

import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/agent_launch_profiles.dart';
import 'package:dsh_app/state/agent_profile_launch.dart';
import 'package:dsh_app/state/features_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/models_state.dart';
import 'package:dsh_app/state/new_chat_modes.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

const _codex = AgentConversationAgent(id: 'codex', model: 'default', theme: 'dark', cli: true);
const _workspace = Workspace(workspaceId: 'ws', path: '/work', title: 'Work', sessionIds: []);
const _alice = ReadListIdentity('alice');
const _bob = ReadListIdentity('bob');

AgentConversation _row(String id, {String agent = 'codex'}) => AgentConversation(
  id: id,
  agent: agent,
  title: 'private prompt in title',
  cwd: '/work',
  status: 'running',
  updatedAt: DateTime.utc(2026, 11, 21),
  nativeId: 'native-$id',
  ownerSessionId: 'owner-$id',
  terminalId: 'terminal-$id',
  canResume: true,
  lastMessage: 'private host reply',
);

class _Identity extends Notifier<ReadListIdentity?> {
  @override
  ReadListIdentity? build() => _alice;
  void select(ReadListIdentity? identity) => state = identity;
}

final _identity = NotifierProvider<_Identity, ReadListIdentity?>(_Identity.new);

class _Backend implements AgentConversationBackend {
  List<AgentConversationAgent>? agents;
  final queries = <AgentHistoryQuery>[];
  final creates =
      <
        ({
          String requestId,
          String agent,
          String? model,
          String? cwd,
          String? workspace,
          String surface,
          String? prompt,
        })
      >[];
  final resumes = <({String id, String requestId, String surface})>[];
  final transcripts = <String>[];
  var reply = Completer<AgentConversation>();
  var items = Completer<List<CollaborationItem>>();

  @override
  Future<List<AgentConversationAgent>?> catalog() async => agents;
  @override
  Future<AgentConversationPage> history(AgentHistoryQuery query) async {
    queries.add(query);
    return AgentConversationPage(conversations: [_row('found')], nextCursor: 'next');
  }

  @override
  Future<AgentConversation> create({
    required String requestId,
    required String agent,
    String? model,
    String? cwd,
    String? workspaceId,
    String surface = 'chat',
    String? prompt,
  }) {
    creates.add((
      requestId: requestId,
      agent: agent,
      model: model,
      cwd: cwd,
      workspace: workspaceId,
      surface: surface,
      prompt: prompt,
    ));
    return reply.future;
  }

  @override
  Future<AgentConversation> resume(String id, {required String requestId, String surface = 'chat'}) {
    resumes.add((id: id, requestId: requestId, surface: surface));
    return reply.future;
  }

  @override
  Future<List<CollaborationItem>> transcript(String id) {
    transcripts.add(id);
    return items.future;
  }
}

ProviderContainer _container(_Backend backend, {_Backend? remote, List<Override> overrides = const []}) {
  final c = ProviderContainer(
    overrides: [
      if (remote == null)
        agentConversationBackendProvider.overrideWithValue(backend)
      else
        agentConversationBackendProvider.overrideWith(
          (ref) => ref.watch(activeHostProvider).isLocal ? backend : remote,
        ),
      readListIdentityProvider.overrideWith((ref) => ref.watch(_identity)),
      if (!overrides.any((entry) => entry.origin == verifiedHostPreferenceIdentityProvider))
        verifiedHostPreferenceIdentityProvider.overrideWithValue(null),
      selectedWorkspaceProvider.overrideWithValue(_workspace),
      ...overrides,
    ],
  );
  addTearDown(c.dispose);
  return c;
}

Future<void> _settle(ProviderContainer c) async {
  await Future<void>.delayed(Duration.zero);
  await c.pump();
}

Future<WidgetRef> _launchRef(WidgetTester tester, ProviderContainer container) async {
  late WidgetRef widgetRef;
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: Consumer(
        builder: (_, ref, _) {
          widgetRef = ref;
          ref.watch(agentConversationCatalogProvider);
          ref.watch(agentWorkbenchProvider);
          return const SizedBox();
        },
      ),
    ),
  );
  await tester.pump();
  return widgetRef;
}

class _HeldPreferences extends InMemorySharedPreferencesStore {
  _HeldPreferences(super.data) : super.withData();
  final release = Completer<void>();
  @override
  Future<Map<String, Object>> getAll() async {
    await release.future;
    return super.getAll();
  }
}

class _WriteFailure extends InMemorySharedPreferencesStore {
  _WriteFailure() : super.withData({});
  bool available = false;
  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (!available) throw PlatformException(code: 'store-unavailable');
    return super.setValue(valueType, key, value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  const first = ModelSelection(provider: 'first', model: 'shared');
  const second = ModelSelection(provider: 'second', model: 'shared', reasoningEffort: 'high');
  const catalog = ModelCatalog(
    defaultSelection: first,
    routableProviders: ['first', 'second'],
    groups: [
      ProviderGroup('first', 'First', [ModelInfo(provider: 'first', id: 'shared', name: 'First model')]),
      ProviderGroup('second', 'Second', [
        ModelInfo(
          provider: 'second',
          id: 'shared',
          name: 'Second model',
          efforts: [ReasoningEffort('high', 'High', null)],
        ),
      ]),
    ],
    failures: [],
  );
  const profile = AgentLaunchProfile(id: 'qa', name: 'Reviewer', agent: 'dsh', selection: second, preset: 'minimal');

  testWidgets('the last edited route, effort and preset survive restart; clearing removes both saved picks', (
    tester,
  ) async {
    Future<WidgetRef> mount() async {
      await tester.pumpWidget(const SizedBox());
      SharedPreferences.resetStatic();
      return _launchRef(
        tester,
        _container(_Backend(), overrides: [currentModelCatalogProvider.overrideWithValue(catalog)]),
      );
    }

    var ref = await mount();
    final key = startAgentLaunchProfile(ref, profile);
    ref.read(agentWorkbenchProvider.notifier).setDraft(key, 'unfinished');
    Future<void> checkRestart(ModelSelection? expected, String? preset) async {
      await tester.pump();
      ref = await mount();
      final tab = ref.read(agentWorkbenchProvider).activeTab!;
      expect((tab.key, tab.displayName, tab.draft), (key, profile.name, 'unfinished'));
      expect(tab.model, expected?.model);
      expect(ref.read(dshDraftModelsProvider)[key]?.toJson(), expected?.toJson());
      expect(ref.read(draftNewChatModesProvider(key)), NewChatModes(preset: preset));
    }

    await checkRestart(second, 'minimal');
    final modes = ref.read(draftNewChatModesProvider(key).notifier);
    modes.selectPermission('read-only');
    modes.selectPreset('standard');
    expect(ref.read(draftNewChatModesProvider(key)), const NewChatModes(preset: 'standard', permission: 'read-only'));
    ref.read(dshDraftModelsProvider.notifier).select(key, first);
    await checkRestart(first, 'standard');
    ref.read(dshDraftModelsProvider.notifier).clear(key);
    ref.read(draftNewChatModesProvider(key).notifier).selectPreset(null);
    await checkRestart(null, null);
  });

  testWidgets('stale native profile rejects missing route, effort or preset and can launch after clearing it', (
    tester,
  ) async {
    final c = _container(
      _Backend(),
      overrides: [
        currentModelCatalogProvider.overrideWithValue(catalog),
        agentPresetsProvider.overrideWith(
          (_) async => const [AgentPresetInfo(id: 'minimal'), AgentPresetInfo(id: 'broken', broken: 'invalid preset')],
        ),
      ],
    );
    final ref = await _launchRef(tester, c);
    c.listen(agentPresetsProvider, (_, _) {});
    await tester.pump();
    final existing = startAgentLaunchProfile(ref, profile);
    c.read(agentWorkbenchProvider.notifier).setDraft(existing, 'work in progress');
    AgentLaunchProfile edited({ModelSelection? selection, String? preset}) =>
        AgentLaunchProfile(id: profile.id, name: profile.name, agent: 'dsh', selection: selection, preset: preset);
    for (final invalid in [
      edited(
        selection: const ModelSelection(provider: 'removed', model: 'shared'),
      ),
      edited(
        selection: const ModelSelection(provider: 'second', model: 'removed'),
      ),
      edited(
        selection: const ModelSelection(provider: 'second', model: 'shared', reasoningEffort: 'removed'),
      ),
      edited(selection: second, preset: 'deleted'),
      edited(preset: 'broken'),
    ]) {
      expect(() => startAgentLaunchProfile(ref, invalid), throwsA(isA<AgentLaunchProfileUnavailable>()));
      final preserved = c.read(agentWorkbenchProvider).tabs.single;
      expect((preserved.key, preserved.draft), (existing, 'work in progress'));
    }
    final noModel = startAgentLaunchProfile(ref, edited(preset: 'minimal'));
    expect(c.read(dshDraftModelsProvider)[noModel], isNull);
    expect(c.read(draftNewChatModesProvider(noModel)).preset, 'minimal');
    final noPreset = startAgentLaunchProfile(ref, edited(selection: second));
    expect(c.read(dshDraftModelsProvider)[noPreset]?.toJson(), second.toJson());
    expect(c.read(draftNewChatModesProvider(noPreset)).preset, isNull);
  });

  for (final legacy in [false, true]) {
    testWidgets('native launch profiles have independent drafts on a ${legacy ? 'legacy' : 'DSH-only'} host', (
      tester,
    ) async {
      final backend = _Backend()..agents = legacy ? null : [const AgentConversationAgent(id: 'dsh')];
      final c = _container(backend);
      final ref = await _launchRef(tester, c);
      const selection = ModelSelection(provider: 'custom', model: 'shared', reasoningEffort: 'high');
      const profile = AgentLaunchProfile(
        id: 'review',
        name: 'Reviewer',
        agent: 'dsh',
        selection: selection,
        preset: 'minimal',
      );
      const plain = AgentLaunchProfile(id: 'plain', name: 'Writer', agent: 'dsh');
      final a = startAgentLaunchProfile(ref, profile);
      final b = startAgentLaunchProfile(ref, plain);
      final tabs = c.read(agentWorkbenchProvider);
      expect(tabs.tabs.map((t) => (t.key, t.displayName, t.model, t.workspaceId)), [
        (a, 'Reviewer', 'shared', 'ws'),
        (b, 'Writer', null, 'ws'),
      ]);
      expect(c.read(dshDraftModelsProvider), {a: selection});
      expect(c.read(draftNewChatModesProvider(a)).preset, 'minimal');
      expect(c.read(draftNewChatModesProvider(b)).isEmpty, isTrue);
      expect(c.read(pendingNewChatModesProvider).isEmpty, isTrue);

      c.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
      expect(c.read(dshDraftModelsProvider), isEmpty);
      expect(c.read(draftNewChatModesProvider(a)).isEmpty, isTrue);
      expect(c.read(agentWorkbenchProvider).tabs, isEmpty);
    });
  }

  testWidgets('external profile uses host routing, launch actions and a restorable display name', (tester) async {
    final backend = _Backend()
      ..agents = [
        const AgentConversationAgent(id: 'codex', model: 'base', models: ['alternate'], chat: false, cli: true),
      ];
    final c = _container(backend);
    final ref = await _launchRef(tester, c);
    const profile = AgentLaunchProfile(id: 'qa', name: 'Code review', agent: 'codex', model: 'alternate');
    final key = startAgentLaunchProfile(ref, profile);
    final wb = c.read(agentWorkbenchProvider.notifier);
    wb.setDraft(key, 'review this change');
    final start = wb.start(key, prompt: c.read(agentWorkbenchProvider).activeTab!.draft);
    final sent = backend.creates.single;
    expect(
      (sent.requestId, sent.agent, sent.model, sent.surface, sent.workspace, sent.cwd, sent.prompt),
      (key, 'codex', 'alternate', 'cli', 'ws', '/work', 'review this change'),
    );
    final row = _row('host-result');
    backend.reply.complete(row);
    await start;
    expect(c.read(agentWorkbenchProvider).activeTab!.displayName, profile.name);
    await wb.resume(key);
    expect((backend.resumes.single.id, backend.resumes.single.surface), (row.id, 'cli'));
    await tester.pump();
    SharedPreferences.resetStatic();
    final restored = _container(_Backend());
    restored.listen(agentWorkbenchProvider, (_, _) {});
    await tester.pump();
    final tab = restored.read(agentWorkbenchProvider).activeTab!;
    expect((tab.key, tab.displayName, tab.conversation!.terminalId), (key, profile.name, row.terminalId));
    expect(AgentConversationTab.fromJson({'key': 'old', 'agent': 'dsh', 'surface': 'chat'}).displayName, isNull);
  });

  testWidgets('external alias rejects stale catalogs and absent host models before changing a draft', (tester) async {
    final local = _Backend()..agents = [_codex];
    final remote = _Backend()..agents = [const AgentConversationAgent(id: 'codex', model: 'other')];
    final c = _container(local, remote: remote);
    final ref = await _launchRef(tester, c);
    const alias = AgentLaunchProfile(id: 'qa', name: 'Remote QA', agent: 'codex', model: 'default');
    final oldKey = startAgentLaunchProfile(ref, alias, surface: 'cli');
    c.read(agentWorkbenchProvider.notifier).setDraft(oldKey, 'local draft');
    expect(c.read(agentWorkbenchProvider).activeTab!.surface, 'cli');
    c.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
    const dsh = AgentLaunchProfile(id: 'writer', name: 'Writer', agent: 'dsh');
    final current = startAgentLaunchProfile(ref, dsh);
    final wb = c.read(agentWorkbenchProvider.notifier);
    wb.setDraft(current, 'keep this');
    void expectUnavailable() {
      expect(() => startAgentLaunchProfile(ref, alias), throwsA(isA<AgentLaunchProfileUnavailable>()));
      final tab = c.read(agentWorkbenchProvider).tabs.single;
      expect((tab.key, tab.draft), (current, 'keep this'));
      expect(c.read(agentWorkbenchProvider).activeKey, current);
      expect(remote.creates, isEmpty);
    }

    expect(c.read(agentConversationCatalogProvider).isLoading, isTrue);
    expectUnavailable();
    await tester.pump();
    expect(c.read(agentConversationCatalogProvider).requireValue!.single.model, 'other');
    expectUnavailable();
    for (final unavailable in <List<AgentConversationAgent>?>[
      [const AgentConversationAgent(id: 'other-agent', model: 'default')],
      [const AgentConversationAgent(id: 'codex', model: 'default', chat: false, cli: false)],
      null,
    ]) {
      remote.agents = unavailable;
      c.invalidate(agentConversationCatalogProvider);
      await tester.pump();
      expect(c.read(agentConversationCatalogProvider).requireValue, unavailable);
      expectUnavailable();
    }
    c.read(activeHostProvider.notifier).select(HostRef.local);
    await tester.pump();
    final restored = c.read(agentWorkbenchProvider).activeTab!;
    expect((restored.key, restored.displayName, restored.draft), (oldKey, alias.name, 'local draft'));
  });

  test('missing preferences retain edits made before and after the failed restore', () async {
    final previous = SharedPreferencesStorePlatform.instance;
    final store = _HeldPreferences({});
    SharedPreferencesStorePlatform.instance = store;
    addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
    final c = _container(_Backend());
    final wb = c.read(agentWorkbenchProvider.notifier);
    final first = wb.newDraft(_codex);
    wb.setDraft(first, 'typed before restore');
    store.release.completeError(MissingPluginException('getAll'));
    await _settle(c);
    expect(c.read(agentWorkbenchProvider).activeTab!.draft, 'typed before restore');
    final second = wb.newDraft(_codex);
    wb.setDraft(first, 'edited after restore');
    wb.close(second);
    await _settle(c);
    final tab = c.read(agentWorkbenchProvider).tabs.single;
    expect((tab.key, tab.draft), (first, 'edited after restore'));
  });

  test('a failed preference write keeps the draft and the next edit persists the whole view', () async {
    final previous = SharedPreferencesStorePlatform.instance;
    final store = _WriteFailure();
    SharedPreferencesStorePlatform.instance = store;
    addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
    final c = _container(_Backend());
    final wb = c.read(agentWorkbenchProvider.notifier);
    final key = wb.newDraft(_codex);
    wb.setDraft(key, 'keep while unavailable');
    await _settle(c);
    expect(c.read(agentWorkbenchProvider).activeTab!.draft, 'keep while unavailable');
    expect((await store.getAll()).keys.where((k) => k.contains('agentWorkbench.')), isEmpty);
    store.available = true;
    wb.setSurface(key, 'cli');
    await _settle(c);
    SharedPreferences.resetStatic();
    final restarted = _container(_Backend());
    restarted.listen(agentWorkbenchProvider, (_, _) {});
    await _settle(restarted);
    final tab = restarted.read(agentWorkbenchProvider).activeTab!;
    expect((tab.key, tab.draft, tab.surface), (key, 'keep while unavailable', 'cli'));
  });

  test('catalog distinguishes legacy, empty and available; equal history queries share the page', () async {
    final backend = _Backend();
    final c = _container(backend);
    c.listen(agentConversationCatalogProvider, (_, _) {});
    expect(await c.read(agentConversationCatalogProvider.future), isNull);
    backend.agents = [];
    expect(await c.refresh(agentConversationCatalogProvider.future), isEmpty);
    backend.agents = [_codex];
    expect(await c.refresh(agentConversationCatalogProvider.future), [_codex]);
    const a = AgentHistoryQuery(cwd: '/work', agent: 'codex', query: 'two words', cursor: 'p/2');
    final b = AgentHistoryQuery(cwd: a.cwd, scope: 'workspace', agent: a.agent, query: a.query, cursor: a.cursor);
    c.listen(agentConversationHistoryProvider(a), (_, _) {});
    expect((await c.read(agentConversationHistoryProvider(b).future)).nextCursor, 'next');
    expect(backend.queries, [a]);
    expect({a, b, const AgentHistoryQuery(scope: 'all')}, hasLength(2));
  });

  test('double send shares one launch, retries its receipt, and preserves edits made during the request', () async {
    final backend = _Backend();
    final c = _container(backend);
    final wb = c.read(agentWorkbenchProvider.notifier);
    final key = wb.newDraft(_codex);
    const prompt = '  exact first line\nsecond line  ';
    wb.setModel(key, 'chosen');
    wb.setDraft(key, prompt);
    final first = wb.start(key, prompt: prompt);
    final second = wb.start(key, prompt: prompt);
    final failures = Future.wait([
      for (final f in [first, second]) expectLater(f, throwsA(isA<DshTransportException>())),
    ]);
    backend.reply.completeError(const DshTransportException('reply lost'));
    await failures;
    final call = backend.creates.single;
    expect(
      (call.agent, call.cwd, call.workspace, call.surface, call.model, call.prompt),
      ('codex', '/work', 'ws', 'chat', 'chosen', prompt),
    );
    backend.reply = Completer();
    final retry = wb.start(key, prompt: prompt);
    expect(backend.creates.last, call);
    wb.setDraft(key, 'next message');
    wb.setModel(key, 'too late');
    final row = _row('created');
    backend.reply.complete(row);
    expect(await retry, same(row));
    expect(await wb.start(key), same(row));
    expect(backend.creates, hasLength(2));
    final tab = c.read(agentWorkbenchProvider).activeTab!;
    expect((tab.key, tab.draft, tab.model), (key, 'next message', 'chosen'));
    expect(wb.open(row, surface: 'cli'), key);
    expect(c.read(agentWorkbenchProvider).tabs, hasLength(1));
    backend.reply = Completer();
    final resumes = [wb.resume(key), wb.resume(key)];
    expect(backend.resumes.single.id, row.id);
    expect(backend.resumes.single.surface, 'cli');
    expect(backend.resumes.single.requestId, isNot(call.requestId));
    backend.reply.complete(row);
    expect(await Future.wait(resumes), [row, row]);
  });

  test('an explicit fresh attempt leaves the original receipt and keeps the draft until acknowledgement', () async {
    final backend = _Backend();
    final c = _container(backend);
    final wb = c.read(agentWorkbenchProvider.notifier);
    final key = wb.newDraft(_codex);
    wb.setDraft(key, 'Initial question');
    final first = wb.start(key, prompt: 'Initial question');
    final failed = expectLater(first, throwsA(isA<DshRemoteException>()));
    backend.reply.completeError(const DshRemoteException('resume-unavailable', 'No exact conversation'));
    await failed;
    expect(backend.creates, hasLength(1));
    wb.setDraft(key, 'Updated question');
    backend.reply = Completer();
    final fresh = wb.start(key, prompt: 'Updated question', newAttempt: true);
    final freshRequest = backend.creates.last;
    expect(freshRequest.requestId, isNot(backend.creates.first.requestId));
    expect(freshRequest.prompt, 'Updated question');
    expect(c.read(agentWorkbenchProvider).activeTab!.draft, 'Updated question');

    final lost = expectLater(fresh, throwsA(isA<DshTransportException>()));
    backend.reply.completeError(const DshTransportException('reply lost'));
    await lost;
    backend.reply = Completer();
    final retry = wb.start(key, prompt: 'Updated question');
    expect(backend.creates.last, freshRequest);
    backend.reply.complete(_row('fresh'));
    expect((await retry).id, 'fresh');
    expect(c.read(agentWorkbenchProvider).activeTab!.draft, isEmpty);
  });

  test('same native selection switches back; native drafts adopt the session created by ChatScreen', () async {
    final c = _container(_Backend());
    final wb = c.read(agentWorkbenchProvider.notifier);
    c.read(currentSessionProvider.notifier).select('native');
    final external = wb.newDraft(_codex);
    wb.setDraft(external, 'unsent');
    expect(c.read(currentSessionProvider), 'native');
    expect(c.read(visibleNativeSessionProvider), isNull);
    wb.showNative('native');
    expect(c.read(agentWorkbenchProvider).activeTab!.dshSessionId, 'native');
    expect(c.read(visibleNativeSessionProvider), 'native');
    wb.activate(external);
    wb.showNative('native');
    expect(c.read(agentWorkbenchProvider).tabs, hasLength(2));
    final draft = wb.newDraft(const AgentConversationAgent(id: 'dsh'));
    expect(c.read(currentSessionProvider), isNull);
    c.read(currentSessionProvider.notifier).select('unrelated-existing-chat');
    expect(c.read(agentWorkbenchProvider).activeKey, isNot(draft));
    expect(c.read(agentWorkbenchProvider).tabs.singleWhere((t) => t.key == draft).dshSessionId, isNull);
    wb.activate(draft);
    c.read(currentSessionProvider.notifier).select('created-natively', creatingDraftKey: draft);
    expect(c.read(agentWorkbenchProvider).activeKey, draft);
    wb.activate(external);
    expect(c.read(agentWorkbenchProvider).activeTab!.draft, 'unsent');
    wb.activate(draft);
    expect(c.read(currentSessionProvider), 'created-natively');
    wb.open(_row('known', agent: 'dsh'));
    expect(c.read(currentSessionProvider), 'native-known');
    wb.close(draft);
    expect(c.read(currentSessionProvider), 'native-known');
    await _settle(c);
  });

  test('restart restores the current target without storing host titles or message previews', () async {
    final c = _container(_Backend());
    final wb = c.read(agentWorkbenchProvider.notifier);
    final key = wb.open(_row('alice-chat'), surface: 'cli');
    wb.setDraft(key, 'my unsent draft');
    await _settle(c);
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(prefs.getKeys().singleWhere((key) => key.startsWith('agentWorkbench.')))!;
    expect(raw, isNot(contains('private prompt')));
    expect(raw, isNot(contains('private host reply')));
    expect(raw, isNot(contains('lastMessage')));
    c.read(_identity.notifier).select(_bob);
    expect(c.read(agentWorkbenchProvider).tabs, isEmpty);
    wb.open(_row('bob-chat'));
    await _settle(c);
    c.read(_identity.notifier).select(null);
    expect(c.read(agentWorkbenchProvider).tabs, isEmpty);
    wb.setDraft(wb.newDraft(_codex), 'unknown identity draft');
    await _settle(c);
    expect(prefs.getKeys().where((k) => k.startsWith('agentWorkbench.')), hasLength(2));

    SharedPreferences.resetStatic();
    final restarted = _container(_Backend());
    restarted.listen(agentWorkbenchProvider, (_, _) {});
    await _settle(restarted);
    final tab = restarted.read(agentWorkbenchProvider).activeTab!;
    expect(
      (tab.key, tab.surface, tab.draft, tab.conversation!.terminalId),
      (key, 'cli', 'my unsent draft', 'terminal-alice-chat'),
    );
    expect(tab.conversation!.lastMessage, isNull);
    restarted.read(_identity.notifier).select(_bob);
    expect(restarted.read(agentWorkbenchProvider).tabs, isEmpty);
    await _settle(restarted);
    expect(restarted.read(agentWorkbenchProvider).activeTab!.conversation!.id, 'bob-chat');
  });

  test('a new display epoch recovers only named unsent drafts of its verified owner', () async {
    final backend = _Backend();
    ProviderContainer open(ReadListIdentity display, ReadListIdentity? owner) {
      final c = _container(backend, overrides: [verifiedHostPreferenceIdentityProvider.overrideWithValue(owner)]);
      c.read(_identity.notifier).select(display);
      c.listen(agentWorkbenchProvider, (_, _) {});
      return c;
    }

    const owner = ReadListIdentity('verified-local-install');
    const oldEpoch = ReadListIdentity('epoch-1');
    const nextEpoch = ReadListIdentity('epoch-0');
    final original = open(oldEpoch, owner);
    final wb = original.read(agentWorkbenchProvider.notifier);
    await _settle(original);
    final live = wb.newDraft(_codex, displayName: 'Live terminal');
    final create = wb.start(live);
    backend.reply.complete(_row('live-pty'));
    await create;
    backend.reply = Completer();
    final bound = wb.newDraft(const AgentConversationAgent(id: 'dsh'), displayName: 'Bound reviewer');
    original.read(currentSessionProvider.notifier).select('bound-session', creatingDraftKey: bound);
    wb.newDraft(_codex);
    final inFlight = wb.newDraft(_codex, displayName: 'Already submitted');
    final failed = wb.start(inFlight, prompt: 'already delivered');
    final rejected = expectLater(failed, throwsA(isA<DshTransportException>()));
    backend.reply.completeError(const DshTransportException('receipt lost'));
    await rejected;
    final alias = wb.newDraft(_codex, displayName: 'Unsent alias', surface: 'cli', model: 'alt');
    final native = wb.newDraft(
      const AgentConversationAgent(id: 'dsh'),
      displayName: 'Reviewer',
      draftModel: second,
      draftPreset: 'minimal',
      workspace: _workspace,
    );
    wb.setDraft(native, 'unsent');
    await _settle(original);
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(prefs.getKeys().singleWhere((k) => k.startsWith('agentWorkbenchDrafts.')))!;
    for (final control in ['live-pty', 'bound-session', 'terminalId', 'resumeRequestId', live, bound, inFlight]) {
      expect(raw, isNot(contains(control)));
    }

    for (final other in [null, _bob]) {
      final isolated = open(nextEpoch, other);
      await _settle(isolated);
      expect(isolated.read(agentWorkbenchProvider).tabs, isEmpty);
    }
    final restarted = open(nextEpoch, owner);
    await _settle(restarted);
    final recovered = restarted.read(agentWorkbenchProvider);
    expect(recovered.tabs.map((t) => t.key), [alias, native]);
    final tab = recovered.activeTab!;
    expect((tab.displayName, tab.draft, tab.draftPreset, tab.workspaceId), ('Reviewer', 'unsent', 'minimal', 'ws'));
    expect(tab.draftModel?.toJson(), second.toJson());
    expect(restarted.read(currentSessionProvider), isNull);
    expect(backend.creates, hasLength(2));
    expect(backend.resumes, isEmpty);

    restarted.read(agentWorkbenchProvider.notifier).close(alias);
    restarted.read(agentWorkbenchProvider.notifier).close(native);
    await _settle(restarted);
    final returned = open(oldEpoch, owner);
    await _settle(returned);
    final oldTabs = returned.read(agentWorkbenchProvider).tabs;
    expect(oldTabs.map((t) => t.key), containsAll([live, bound, inFlight]));
    expect(oldTabs.any((t) => t.key == alias || t.key == native), isFalse);
    expect(oldTabs.firstWhere((t) => t.key == live).conversation!.terminalId, 'terminal-live-pty');
    expect(oldTabs.firstWhere((t) => t.key == bound).dshSessionId, 'bound-session');
  });

  test('first draft on a replacement account cannot adopt the previous native selection', () async {
    final c = _container(_Backend());
    final wb = c.read(agentWorkbenchProvider.notifier);
    wb.open(_row('private-native', agent: 'dsh'));
    expect(c.read(currentSessionProvider), 'native-private-native');
    c.read(_identity.notifier).select(_bob);
    final bob = c.read(agentWorkbenchProvider.notifier).newDraft(_codex);
    await _settle(c);
    final view = c.read(agentWorkbenchProvider);
    expect(view.tabs.single.key, bob);
    expect(view.activeTab!.dshSessionId, isNull);
    expect(c.read(currentSessionProvider), isNull);
  });

  for (final boundary in ['host', 'identity']) {
    test('A → B → A while the first preference read is pending ($boundary)', () async {
      final initial = SharedPreferencesStorePlatform.instance;
      final held = _HeldPreferences({});
      SharedPreferencesStorePlatform.instance = held;
      addTearDown(() => SharedPreferencesStorePlatform.instance = initial);
      final c = _container(_Backend());
      final seen = <String?>[];
      c.listen(agentWorkbenchProvider, (_, s) => seen.add(s.activeTab?.conversation?.id));
      final wb = c.read(agentWorkbenchProvider.notifier);
      wb.open(_row('old-A'));
      void switchTo(bool b) {
        if (boundary == 'host') {
          c.read(activeHostProvider.notifier).select(b ? const HostRef.ssh('other') : HostRef.local);
        } else {
          c.read(_identity.notifier).select(b ? _bob : _alice);
        }
        expect(c.read(agentWorkbenchProvider).tabs, isEmpty);
      }

      switchTo(true);
      wb.open(_row('B'));
      switchTo(false);
      wb.open(_row('new-A'));
      seen.clear();
      held.release.complete();
      await _settle(c);
      expect(seen, isNot(contains('old-A')));
      expect(seen, isNot(contains('B')));
      expect(c.read(agentWorkbenchProvider).activeTab!.conversation!.id, 'new-A');
      expect(c.read(agentWorkbenchProvider).tabs.map((t) => t.conversation!.id), ['old-A', 'new-A']);
      switchTo(true);
      await _settle(c);
      expect(c.read(agentWorkbenchProvider).tabs.single.conversation!.id, 'B');
    });
  }

  test('late create cannot reattach to a closed tab, a different identity, or a returned host', () async {
    final backend = _Backend();
    final c = _container(backend);
    final wb = c.read(agentWorkbenchProvider.notifier);
    for (final action in ['close', 'identity', 'host']) {
      backend.reply = Completer();
      final key = wb.newDraft(_codex);
      final late = wb.start(key);
      switch (action) {
        case 'close':
          wb.close(key);
        case 'identity':
          c.read(_identity.notifier).select(_bob);
          expect(c.read(agentWorkbenchProvider).tabs, isEmpty);
          c.read(_identity.notifier).select(_alice);
        case 'host':
          c.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
          expect(c.read(agentWorkbenchProvider).tabs, isEmpty);
          c.read(activeHostProvider.notifier).select(HostRef.local);
      }
      final current = c.read(agentWorkbenchProvider.notifier).newDraft(_codex);
      final check = expectLater(late, throwsA(isA<DshClosedException>()));
      backend.reply.complete(_row('late'));
      await check;
      expect(c.read(agentWorkbenchProvider).activeKey, current);
      expect(c.read(agentWorkbenchProvider).tabs.every((t) => t.conversation == null), isTrue);
    }
  });

  testWidgets('transcript polls serially, ignores invalidated replies, and stops when disposed', (tester) async {
    final backend = _Backend();
    final c = _container(backend);
    final p = agentConversationTranscriptProvider('opaque/id');
    final sub = c.listen(p, (_, _) {});
    await tester.pump(const Duration(seconds: 6));
    expect(backend.transcripts, ['opaque/id']);
    const message = CollaborationItem(id: 'a', kind: 'text', title: '', text: 'latest');
    final old = backend.items;
    backend.items = Completer();
    c.invalidate(p);
    c.read(p);
    backend.items.complete([message]);
    await tester.pump();
    old.complete([]);
    await tester.pump();
    expect(c.read(p).value, [message]);
    backend.items = Completer();
    await tester.pump(const Duration(seconds: 2));
    c.read(p);
    expect(backend.transcripts, hasLength(3));
    sub.close();
    await tester.pump();
    backend.items.complete([]);
    await tester.pump(const Duration(seconds: 5));
    expect(c.exists(p), isFalse);
    expect(backend.transcripts, hasLength(3));
  });

  test('changing account on the same client clears retained transcript and history while the new reads run', () async {
    final backend = _Backend();
    final c = _container(backend);
    final transcript = agentConversationTranscriptProvider('same-opaque-id');
    final history = agentConversationHistoryProvider(const AgentHistoryQuery());
    c.listen(transcript, (_, _) {});
    c.listen(history, (_, _) {});
    const a = CollaborationItem(id: 'a', kind: 'text', title: '', text: 'account A reply');
    backend.items.complete([a]);
    expect(await c.read(transcript.future), [a]);
    final oldRow = (await c.read(history.future)).conversations.single;
    backend.items = Completer();
    c.read(_identity.notifier).select(_bob);
    expect(c.read(transcript).value ?? [], isEmpty);
    expect(c.read(history).value?.conversations ?? [], isEmpty);
    expect(() => c.read(agentWorkbenchProvider.notifier).open(oldRow), throwsA(isA<DshClosedException>()));
    final refreshed = c.read(transcript.future);
    const b = CollaborationItem(id: 'b', kind: 'text', title: '', text: 'account B reply');
    backend.items.complete([b]);
    expect(await refreshed, [b]);
    expect((await c.read(history.future)).conversations, isNotEmpty);
  });

  test(
    'tracks in-memory titles from first prompt and host history without saving prompts or resurrecting control fields',
    () async {
      final backend = _Backend();
      final c = _container(backend);
      final wb = c.read(agentWorkbenchProvider.notifier);

      final key = wb.newDraft(_codex);
      final prompt = '  Investigate cache miss\nwith extra details  ';
      final pendingCreate = wb.start(key, prompt: prompt);
      final staleLive = AgentConversation(
        id: 'codex:1',
        agent: 'codex',
        title: 'codex',
        cwd: '/work',
        status: 'running',
        updatedAt: DateTime.utc(2026, 11, 21, 8, 0),
        ownerSessionId: 'owner-1',
        terminalId: 'pty-stale-1',
        canResume: true,
      );
      backend.reply.complete(staleLive);
      expect(await pendingCreate, same(staleLive));
      await _settle(c);

      // First-prompt fallback is held only in memory, never saved in SharedPreferences.
      expect(c.read(agentConversationTitlesProvider)['codex:1'], 'Investigate cache miss');
      final prefs = await SharedPreferences.getInstance();
      final rawPrefs = prefs.getString(prefs.getKeys().singleWhere((k) => k.startsWith('agentWorkbench.')))!;
      expect(rawPrefs, isNot(contains('Investigate cache miss')));
      expect(rawPrefs, isNot(contains('with extra details')));

      // Authoritative stopped history row upgrades the title and keeps terminalId=null / canResume=false.
      final stoppedHistory = AgentConversation(
        id: 'codex:1',
        agent: 'codex',
        title: 'Host summary: cache miss',
        cwd: '/work',
        status: 'stopped',
        updatedAt: DateTime.utc(2026, 11, 21, 8, 5),
        ownerSessionId: 'owner-1',
        terminalId: null,
        canResume: false,
      );
      c.read(agentConversationTitlesProvider.notifier).observeHostRows([stoppedHistory]);
      expect(c.read(agentConversationTitlesProvider)['codex:1'], 'Host summary: cache miss');

      // Placeholder history row cannot overwrite a confirmed host title.
      c.read(agentConversationTitlesProvider.notifier).observeHostRows([staleLive]);
      expect(c.read(agentConversationTitlesProvider)['codex:1'], 'Host summary: cache miss');

      // Opening the stopped row replaces tab conversation with the exact row — no terminal/resume resurrection.
      wb.open(stoppedHistory);
      final reopened = c.read(agentWorkbenchProvider).activeTab!.conversation!;
      expect(reopened, same(stoppedHistory));
      expect(reopened.status, 'stopped');
      expect(reopened.terminalId, isNull);
      expect(reopened.canResume, isFalse);

      // Switching identity clears the process-local title map.
      c.read(_identity.notifier).select(_bob);
      expect(c.read(agentConversationTitlesProvider), isEmpty);
    },
  );
}
