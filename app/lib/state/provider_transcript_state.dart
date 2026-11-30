// Process-local, host-identity-scoped UI memory for external agent and
// collaboration touch transcripts: saved reading positions (anchor + offset /
// pinned state + compact tail fingerprint) and per-item detail expansion states
// across mode switches, tab revisits, and page revisits. Never persisted to
// disk, never retains transcript message bodies, and isolated per ProviderScope
// and host identity.

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'hosts_state.dart';
import 'read_list_identity.dart';

/// Identifies one transcript surface owner (host + verified identity) and
/// conversation or collaboration task.
typedef ProviderTranscriptScopeKey = ({String ownerKey, String conversationKey});

/// Builds a stable owner key scoped to both the selected [host] and the
/// verified [identity] digest when available, so switching hosts or identities
/// isolates reading positions and expanded details cleanly.
String providerTranscriptOwnerKey(HostRef host, ReadListIdentity? identity) {
  final digest = identity?.digest;
  return digest == null || digest.isEmpty
      ? '${host.kind.name}:${host.id}'
      : '${host.kind.name}:${host.id}:$digest';
}

/// Value equality for two [CollaborationItem] instances (the wire model does
/// not override `operator ==`, so every poll yields fresh instances).
bool sameTranscriptItem(CollaborationItem a, CollaborationItem b) =>
    a.id == b.id && a.kind == b.kind && a.title == b.title && a.text == b.text;

/// Value equality for two ordered transcript snapshots. Distinguishes
/// unchanged polls from appends, same-ID text growth/shrink, same-length edits,
/// and constant-length (e.g. 256-item) sliding window replacements.
bool sameTranscriptItems(List<CollaborationItem> a, List<CollaborationItem> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (!sameTranscriptItem(a[i], b[i])) return false;
  }
  return true;
}

/// Compact O(1) tail fingerprint of a transcript snapshot (count plus tail
/// item identity, length, and hashes). Retains zero transcript body text and
/// never scans historical items while detecting appends, 256-item rollovers,
/// and same-ID tail growth, shrink, or same-length edits on revisit.
typedef ProviderTranscriptTailFingerprint = ({
  int count,
  String lastId,
  String lastKind,
  int lastTextLength,
  int lastTextHash,
  int lastTitleHash,
});

ProviderTranscriptTailFingerprint providerTranscriptTailFingerprint(List<CollaborationItem> items) {
  if (items.isEmpty) {
    return (count: 0, lastId: '', lastKind: '', lastTextLength: 0, lastTextHash: 0, lastTitleHash: 0);
  }
  final last = items.last;
  return (
    count: items.length,
    lastId: last.id,
    lastKind: last.kind,
    lastTextLength: last.text.length,
    lastTextHash: last.text.hashCode,
    lastTitleHash: last.title.hashCode,
  );
}

/// Captured reading position for one transcript scope. Retains only anchor
/// geometry and (when unpinned) a compact [ProviderTranscriptTailFingerprint] —
/// never transcript body text.
@immutable
class ProviderTranscriptScrollSnapshot {
  const ProviderTranscriptScrollSnapshot({
    required this.pinned,
    this.anchorItemId,
    this.anchorTopOffset,
    this.extentAfter,
    this.hasNewOutput = false,
    this.fingerprint,
  });

  final bool pinned;
  final String? anchorItemId;
  final double? anchorTopOffset;
  final double? extentAfter;
  final bool hasNewOutput;
  final ProviderTranscriptTailFingerprint? fingerprint;
}

class _ScopeEntry {
  ProviderTranscriptScrollSnapshot? scroll;
  final Map<String, bool> expanded = <String, bool>{};
}

/// Bounded in-memory store for transcript reading positions and row expansion
/// states, scoped per [ProviderTranscriptScopeKey].
class ProviderTranscriptViewMemory {
  static const _maxScopes = 64;
  static const _maxExpandedPerScope = 256;

  final Map<ProviderTranscriptScopeKey, _ScopeEntry> _entries = <ProviderTranscriptScopeKey, _ScopeEntry>{};

  _ScopeEntry _touch(ProviderTranscriptScopeKey scope) {
    final existing = _entries.remove(scope);
    final entry = existing ?? _ScopeEntry();
    _entries[scope] = entry;
    while (_entries.length > _maxScopes) {
      _entries.remove(_entries.keys.first);
    }
    return entry;
  }

  ProviderTranscriptScrollSnapshot? readingPosition(ProviderTranscriptScopeKey scope) => _entries[scope]?.scroll;

  void saveReadingPosition(ProviderTranscriptScopeKey scope, ProviderTranscriptScrollSnapshot snapshot) {
    _touch(scope).scroll = snapshot;
  }

  bool? itemExpanded(ProviderTranscriptScopeKey scope, String itemKey) => _entries[scope]?.expanded[itemKey];

  void setItemExpanded(ProviderTranscriptScopeKey scope, String itemKey, bool expanded) {
    final map = _touch(scope).expanded;
    map.remove(itemKey);
    map[itemKey] = expanded;
    while (map.length > _maxExpandedPerScope) {
      map.remove(map.keys.first);
    }
  }
}

final providerTranscriptViewMemoryProvider = Provider<ProviderTranscriptViewMemory>(
  (ref) => ProviderTranscriptViewMemory(),
);
