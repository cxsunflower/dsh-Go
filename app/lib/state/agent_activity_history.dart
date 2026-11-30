import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'agent_conversations_state.dart';
import 'hosts_state.dart';
import 'read_list_cache.dart';
import 'read_list_identity.dart';

const _all = AgentHistoryQuery(scope: 'all');
typedef _Owner = ({HostRef host, ReadListIdentity? identity, AgentConversationBackend backend});

final agentActivityHistoryProvider = Provider.autoDispose<AsyncValue<List<AgentConversation>>>((ref) {
  final backend = ref.watch(agentConversationBackendProvider);
  final supported =
      backend != null &&
      ref.watch(
        agentConversationCatalogProvider.select((value) => !value.isLoading && !value.hasError && value.value != null),
      );
  if (!supported) {
    return const AsyncData([]);
  }
  final history = _completeHistory((
    host: ref.watch(activeHostProvider),
    identity: ref.watch(readListIdentityProvider),
    backend: backend,
  ));
  final lifecycle = AppLifecycleListener(
    onStateChange: (state) {
      if (state == AppLifecycleState.resumed && !ref.isPaused) ref.read(history.notifier).refresh();
    },
  );
  final timer = Timer.periodic(const Duration(seconds: 30), (_) {
    final state = WidgetsBinding.instance.lifecycleState;
    if (!ref.isPaused && (state == null || state == AppLifecycleState.resumed)) ref.read(history.notifier).refresh();
  });
  ref.onDispose(() {
    timer.cancel();
    lifecycle.dispose();
  });
  return ref.watch(history);
});

void refreshAgentActivityHistory(WidgetRef ref) {
  if (!ref.exists(agentActivityHistoryProvider)) return;
  final backend = ref.read(agentConversationBackendProvider);
  if (backend == null) return;
  final history = _completeHistory((
    host: ref.read(activeHostProvider),
    identity: ref.read(readListIdentityProvider),
    backend: backend,
  ));
  if (ref.exists(history)) ref.read(history.notifier).refresh();
}

final _completeHistory = AsyncNotifierProvider.autoDispose.family<_CompleteHistory, List<AgentConversation>, _Owner>(
  _CompleteHistory.new,
  retry: (_, _) => null,
);

class _CompleteHistory extends AsyncNotifier<List<AgentConversation>> {
  _CompleteHistory(this.owner);
  final _Owner owner;
  Future<void>? _reading;

  void refresh() {
    if (!state.isLoading) ref.invalidate(agentConversationHistoryProvider(_all));
  }

  @override
  Future<List<AgentConversation>> build() async {
    final current = ref;
    bool stillOwned() =>
        current.mounted &&
        current.read(activeHostProvider) == owner.host &&
        current.read(readListIdentityProvider) == owner.identity &&
        identical(current.read(agentConversationBackendProvider), owner.backend);
    final first = agentConversationHistoryProvider(_all);
    final error = current.watch(first.select((value) => value.error));
    if (error != null) Error.throwWithStackTrace(error, current.read(first).stackTrace!);
    var page = await current.watch(first.future);
    if (!stillOwned()) return const [];
    final previous = _reading;
    final done = Completer<void>();
    _reading = done.future;
    try {
      if (previous != null) await previous;
      final rows = <String, AgentConversation>{};
      final cursors = <String>{};
      while (stillOwned()) {
        for (final row in page.conversations) {
          rows.putIfAbsent(row.id, () => row);
        }
        final cursor = page.nextCursor;
        if (cursor == null || cursor.isEmpty) break;
        if (!cursors.add(cursor)) throw const DshProtocolException('Repeated conversation history cursor');
        page = await owner.backend.history(AgentHistoryQuery(scope: 'all', cursor: cursor));
      }
      if (!stillOwned()) return const [];
      final cache = current.read(readListCacheProvider);
      for (final row in rows.values) {
        cache.stamp(row, owner.identity, owner.backend);
      }
      current.read(agentConversationTitlesProvider.notifier).observeHostRows(rows.values);
      return List.unmodifiable(rows.values);
    } finally {
      done.complete();
      if (identical(_reading, done.future)) _reading = null;
    }
  }
}
