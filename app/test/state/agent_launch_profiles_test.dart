import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/agent_launch_profiles.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

const _alice = ReadListIdentity('account-a');
const _bob = ReadListIdentity('account-b');
const _selection = ModelSelection(provider: 'native-provider', model: 'native-model', reasoningEffort: 'high');
const _native = AgentLaunchProfile(id: 'one', name: 'Review', agent: 'dsh', selection: _selection, preset: 'reviewer');
const _external = AgentLaunchProfile(id: 'two', name: 'Work', agent: 'codex', model: 'external-model');
final _profiles = agentLaunchProfilesProvider;

class _Host extends ActiveHostController {
  @override
  HostRef build() => HostRef.local;
  @override
  void select(HostRef host) => state = host;
}

class _Identity extends Notifier<ReadListIdentity?> {
  @override
  ReadListIdentity? build() => _alice;
  void select(ReadListIdentity? value) => state = value;
}

final _identity = NotifierProvider<_Identity, ReadListIdentity?>(_Identity.new);

ProviderContainer _container() {
  final container = ProviderContainer(
    overrides: [
      activeHostProvider.overrideWith(_Host.new),
      activeConnectionProvider.overrideWithValue(const AsyncData(null)),
      localRuntimeProvider.overrideWithBuild((ref, _) => const LocalRuntimeState()),
      localReadListRootProvider.overrideWithValue(const AsyncData(null)),
      readListIdentityProvider.overrideWith((ref) => ref.watch(_identity)),
      verifiedHostPreferenceIdentityProvider.overrideWith((ref) {
        final host = ref.watch(activeHostProvider);
        final user = ref.watch(_identity);
        return user == null ? null : ReadListIdentity.of([host.kind.name, host.id, user.digest]);
      }),
    ],
  );
  addTearDown(container.dispose);
  container.listen(_profiles, (_, _) {});
  return container;
}

final class _Store extends InMemorySharedPreferencesAsync {
  _Store() : super.empty();
  Future<void> Function()? nextRead, nextWrite;

  @override
  Future<String?> getString(String key, SharedPreferencesOptions options) async {
    final before = nextRead;
    nextRead = null;
    final value = await super.getString(key, options);
    if (before != null) await before();
    return value;
  }

  @override
  Future<bool> setString(String key, String value, SharedPreferencesOptions options) async {
    final before = nextWrite;
    nextWrite = null;
    if (before != null) await before();
    return super.setString(key, value, options);
  }
}

void main() {
  late _Store store;
  setUp(() {
    final previous = SharedPreferencesAsyncPlatform.instance;
    SharedPreferencesAsyncPlatform.instance = store = _Store();
    addTearDown(() => SharedPreferencesAsyncPlatform.instance = previous);
  });

  test('native and external profiles round-trip with caller ids, upsert in place, and remove durably', () async {
    final c = _container();
    expect(await c.read(_profiles.future), isEmpty);
    final edits = c.read(_profiles.notifier);
    await Future.wait([edits.save(_native), edits.save(_external)]);
    final prefs = SharedPreferencesAsync();
    final stored = await prefs.getAll();
    final key = stored.keys.single;
    expect(key, matches(RegExp(r'^agentLaunchProfiles\.v2\.[a-f0-9]{64}$')));
    expect(jsonDecode(stored[key] as String), {
      'one': {'name': 'Review', 'agent': 'dsh', 'selection': _selection.toJson(), 'preset': 'reviewer'},
      'two': {'name': 'Work', 'agent': 'codex', 'model': 'external-model'},
    });
    c.dispose();

    final restarted = _container();
    final rows = await restarted.read(_profiles.future);
    expect(rows.map((p) => p.id), ['one', 'two']);
    expect(
      (rows.first.name, rows.first.agent, rows.first.preset, rows.first.model),
      ('Review', 'dsh', 'reviewer', null),
    );
    expect(rows.first.selection?.toJson(), _selection.toJson());
    expect(
      (rows.last.agent, rows.last.model, rows.last.preset, rows.last.selection),
      ('codex', 'external-model', null, null),
    );
    final id = uuidV4();
    final edit = restarted.read(_profiles.notifier);
    await Future.wait([
      edit.save(const AgentLaunchProfile(id: 'one', name: 'Host default', agent: 'dsh')),
      edit.save(AgentLaunchProfile(id: id, name: 'Second Codex', agent: 'codex')),
      edit.remove('two'),
    ]);
    final updated = await _container().read(_profiles.future);
    expect(updated.map((p) => p.id), ['one', id]);
    expect((updated.first.name, updated.first.selection, updated.first.preset), ('Host default', null, null));
    expect(updated.last.model, isNull);
  });

  test('migrates only the verified legacy key and a later removal survives restart', () async {
    final prefs = SharedPreferencesAsync();
    String legacy(ReadListIdentity user) =>
        'agentLaunchProfiles.v1.${ReadListIdentity.of(['local', 'local', user.digest]).digest}';
    final alice = legacy(_alice), bob = legacy(_bob);
    await prefs.setString(
      bob,
      jsonEncode({
        'other': {'name': 'Other account', 'agent': 'dsh'},
      }),
    );
    final c = _container();
    expect(await c.read(_profiles.future), isEmpty);
    await prefs.setString(
      alice,
      jsonEncode({
        'review': {'name': 'Reviewer', 'agent': 'dsh', 'preset': 'minimal'},
      }),
    );
    final migrated = (await c.refresh(_profiles.future)).single;
    expect((migrated.id, migrated.preset), ('review', 'minimal'));
    expect((await prefs.getKeys()).where((k) => k.startsWith('agentLaunchProfiles.v2.')), hasLength(1));
    await c.read(_profiles.notifier).remove('review');
    expect(await _container().read(_profiles.future), isEmpty);
    expect(await prefs.getString(bob), contains('Other account'));
  });

  test('local, SSH, relay and verified identities have separate profiles', () async {
    final c = _container();
    final host = c.read(activeHostProvider.notifier);
    final account = c.read(_identity.notifier);
    final edit = c.read(_profiles.notifier);
    await edit.save(_native);
    for (final remote in [const HostRef.ssh('local'), const HostRef.relay('local', name: 'Private display name')]) {
      host.select(remote);
      expect(await c.read(_profiles.future), isEmpty);
      await edit.save(_external);
    }
    host.select(HostRef.local);
    expect((await c.read(_profiles.future)).single.name, _native.name);
    account.select(_bob);
    expect(await c.read(_profiles.future), isEmpty);
    await edit.save(_external);
    account.select(null);
    expect(await c.read(_profiles.future), isEmpty);
    await expectLater(edit.save(_native), throwsStateError);
    await expectLater(edit.remove(_external.id), throwsStateError);
    host.select(const HostRef.ssh('local'));
    expect(await c.read(_profiles.future), isEmpty);
    await expectLater(edit.save(_native), throwsStateError);
    expect(await SharedPreferencesAsync().getKeys(), hasLength(4));
    host.select(HostRef.local);
    account.select(_alice);
    expect((await c.read(_profiles.future)).single.name, _native.name);
  });

  test('a delayed read and the previous AsyncValue cannot expose another identity', () async {
    final c = _container();
    final account = c.read(_identity.notifier);
    final edit = c.read(_profiles.notifier);
    await edit.save(_native);
    account.select(_bob);
    await c.read(_profiles.future);
    await edit.save(_external);

    final entered = Completer<void>(), release = Completer<void>();
    store.nextRead = () {
      entered.complete();
      return release.future;
    };
    account.select(_alice);
    final pending = c.read(_profiles);
    expect(pending.isLoading, isTrue);
    expect(pending.value ?? [], isEmpty);
    await entered.future;
    account.select(_bob);
    expect((await c.read(_profiles.future)).single.id, _external.id);
    final seen = <String>[];
    c.listen(_profiles, (_, next) => seen.addAll(next.value?.map((p) => p.id) ?? []));
    release.complete();
    await Future<void>.delayed(Duration.zero);
    expect(seen, isNot(contains(_native.id)));
    expect(c.read(_profiles).requireValue.single.id, _external.id);
  });

  test('pending and queued edits stay on their original host through A → B → A', () async {
    final c = _container();
    final host = c.read(activeHostProvider.notifier);
    final edit = c.read(_profiles.notifier);
    await edit.save(_native);
    final entered = Completer<void>(), release = Completer<void>();
    store.nextWrite = () {
      entered.complete();
      return release.future;
    };
    final saving = edit.save(_external);
    await entered.future;
    final removing = edit.remove(_native.id);
    host.select(const HostRef.ssh('laptop'));
    expect(await c.read(_profiles.future), isEmpty);
    const other = AgentLaunchProfile(id: 'two', name: 'Laptop', agent: 'codex');
    await edit.save(other);
    host.select(HostRef.local);
    final returning = c.read(_profiles.future);
    expect(c.read(_profiles).value ?? [], isEmpty);
    release.complete();
    await Future.wait([saving, removing]);
    expect((await returning).single.name, _external.name);
    host.select(const HostRef.ssh('laptop'));
    expect((await c.read(_profiles.future)).single.name, other.name);
  });

  test('an edit during restore commits to the original identity after switching away', () async {
    await _container().read(_profiles.notifier).save(_native);
    final entered = Completer<void>(), release = Completer<void>();
    store.nextRead = () {
      entered.complete();
      return release.future;
    };
    final c = _container();
    await entered.future;
    final saving = c.read(_profiles.notifier).save(_external);
    c.read(_identity.notifier).select(_bob);
    expect(await c.read(_profiles.future), isEmpty);
    release.complete();
    await saving;
    expect(c.read(_profiles).requireValue, isEmpty);
    c.read(_identity.notifier).select(_alice);
    expect((await c.read(_profiles.future)).map((p) => p.id), [_native.id, _external.id]);
  });

  test('failed reads and writes report errors and recover without committing failed edits', () async {
    Future<void> fail() async => throw StateError('private platform error');
    store.nextRead = fail;
    final c = _container();
    await expectLater(
      c.read(_profiles.future),
      throwsA(isA<StateError>().having((e) => e.message, 'message', 'Could not read saved agent launch profiles.')),
    );
    expect(c.read(_profiles).hasError, isTrue);
    expect(await c.refresh(_profiles.future), isEmpty);
    final edit = c.read(_profiles.notifier);
    await edit.save(_native);
    store.nextWrite = fail;
    await expectLater(
      edit.save(_external),
      throwsA(isA<StateError>().having((e) => e.message, 'message', 'Could not save agent launch profiles.')),
    );
    store.nextWrite = fail;
    await expectLater(edit.remove(_native.id), throwsStateError);
    expect(c.read(_profiles).requireValue.single.id, _native.id);
    expect((await _container().read(_profiles.future)).single.id, _native.id);
    await edit.remove(_native.id);
    expect(await _container().read(_profiles.future), isEmpty);
  });

  test('rejects blank fields and mismatched native and external settings before writing', () async {
    final edit = _container().read(_profiles.notifier);
    for (final profile in const [
      AgentLaunchProfile(id: '', name: 'Name', agent: 'dsh'),
      AgentLaunchProfile(id: 'one', name: '  ', agent: 'dsh'),
      AgentLaunchProfile(id: 'one', name: 'Name', agent: ''),
      AgentLaunchProfile(id: 'one', name: 'Name', agent: 'codex', selection: _selection),
      AgentLaunchProfile(id: 'one', name: 'Name', agent: 'codex', preset: 'reviewer'),
      AgentLaunchProfile(id: 'one', name: 'Name', agent: 'dsh', model: 'unqualified'),
      AgentLaunchProfile(
        id: 'one',
        name: 'Name',
        agent: 'dsh',
        selection: ModelSelection(provider: ' ', model: 'm'),
      ),
    ]) {
      await expectLater(edit.save(profile), throwsArgumentError);
    }
    expect(await SharedPreferencesAsync().getKeys(), isEmpty);
  });

  test('corrupt or mistyped storage is reported without overwriting the original', () async {
    final c = _container();
    final edit = c.read(_profiles.notifier);
    await edit.save(_native);
    final prefs = SharedPreferencesAsync();
    final key = (await prefs.getKeys()).single;
    for (final raw in [
      'private malformed text',
      jsonEncode({
        'one': {'name': 42, 'agent': 'dsh'},
      }),
      jsonEncode({
        'one': {
          'name': 'Name',
          'agent': 'dsh',
          'selection': {'provider': 'p', 'model': 'm', 'reasoningEffort': false},
        },
      }),
    ]) {
      await prefs.setString(key, raw);
      final error = throwsA(
        isA<FormatException>().having(
          (e) => e.toString(),
          'message',
          'FormatException: Invalid saved agent launch profiles.',
        ),
      );
      await expectLater(c.refresh(_profiles.future), error);
      await expectLater(edit.save(_external), error);
      expect(await prefs.getString(key), raw);
    }
  });
}
