/// Mixed-agent tasks belonging to one Lead on an authenticated dsh-Go host.
library;

import 'dart:convert';

import 'carrier.dart';
import 'connection.dart';
import 'errors.dart';
import 'json.dart';
import 'session_api.dart';

const _path = '/dsh-go/v1/collaboration';

class CollaborationBoard {
  const CollaborationBoard({required this.agents, required this.tasks, this.themes = const {}});

  final List<String> agents;
  final List<CollaborationTask> tasks;
  final Map<String, String> themes;
}

class CollaborationTask {
  const CollaborationTask({
    required this.id,
    required this.title,
    required this.description,
    required this.agent,
    required this.status,
    this.write = false,
    this.blockedBy = const [],
    this.sourceTaskId,
    this.terminalId,
    this.sessionId,
    this.cwd,
    this.error,
    this.result,
  });

  factory CollaborationTask.fromJson(Object? value) {
    final row = asMap(value);
    if (row == null) throw const DshProtocolException('Missing collaboration task');
    return CollaborationTask(
      id: _requiredString(row, 'id'),
      title: _requiredString(row, 'title'),
      description: asString(row['description']) ?? '',
      agent: _requiredString(row, 'agent'),
      status: _requiredString(row, 'status'),
      write: row['write'] == true,
      blockedBy: asStringList(row['blockedBy']),
      sourceTaskId: asString(row['sourceTaskId']),
      terminalId: asString(row['terminalId']),
      sessionId: asString(row['sessionId']),
      cwd: asString(row['cwd']),
      error: asString(row['error']),
      result: asString(row['result']),
    );
  }

  final String id, title, description, agent, status;
  final bool write;
  final List<String> blockedBy;
  final String? sourceTaskId, terminalId, sessionId, cwd, error, result;
}

/// One event from the underlying agent's transcript, in the host's order.
class CollaborationItem {
  const CollaborationItem({required this.id, required this.kind, required this.title, required this.text});

  factory CollaborationItem.fromJson(Object? value) {
    final row = asMap(value);
    if (row == null) throw const DshProtocolException('Missing collaboration transcript item');
    return CollaborationItem(
      id: _requiredString(row, 'id'),
      kind: _requiredString(row, 'kind'),
      title: asString(row['title']) ?? '',
      text: asString(row['text']) ?? '',
    );
  }

  final String id, kind, title, text;
}

class CollaborationCleanupItem {
  const CollaborationCleanupItem({
    required this.taskId,
    required this.title,
    required this.agent,
    required this.status,
    required this.cwd,
    required this.dirty,
    required this.evaluation,
    required this.reason,
    this.outcome,
  });

  factory CollaborationCleanupItem.fromJson(Object? value) {
    final row = asMap(value);
    if (row == null || row['dirty'] is! bool || (row['cwd'] != null && row['cwd'] is! String)) {
      throw const DshProtocolException('Invalid collaboration cleanup item');
    }
    final evaluation = _requiredString(row, 'evaluation');
    final outcome = asString(row['outcome']);
    if (!const {
      'removable', 'kept-running', 'kept-dependent-review', 'kept-dirty', 'kept-primary', 'kept-missing',
    }.contains(evaluation) || (row.containsKey('outcome') && !const {'removed', 'skipped'}.contains(outcome))) {
      throw const DshProtocolException('Invalid collaboration cleanup outcome');
    }
    return CollaborationCleanupItem(
      taskId: _requiredString(row, 'taskId'),
      title: _requiredString(row, 'title'),
      agent: _requiredString(row, 'agent'),
      status: _requiredString(row, 'status'),
      cwd: asString(row['cwd']),
      dirty: row['dirty'] as bool,
      evaluation: evaluation,
      reason: _requiredString(row, 'reason'),
      outcome: outcome,
    );
  }

  final String taskId, title, agent, status, evaluation, reason;
  final String? cwd, outcome;
  final bool dirty;
}

class CollaborationCleanupResult {
  const CollaborationCleanupResult({required this.items});

  final List<CollaborationCleanupItem> items;
}

String _requiredString(JsonMap row, String key) {
  final value = asString(row[key]);
  if (value == null || value.isEmpty) throw DshProtocolException('Missing collaboration field $key');
  return value;
}

JsonMap _envelope(DshHttpResponse response) {
  final body = response.contentType == 'application/json' ? asMap(tryDecodeJson(response.text)) : null;
  if (response.statusCode < 200 || response.statusCode >= 300) {
    final error = asMap(body?['error']);
    if (error != null && error['code'] is String) throw DshRemoteException.fromJson(error);
    throw DshHttpException(response.statusCode, 'Collaboration request failed');
  }
  if (body == null || body['version'] != 1) throw const DshProtocolException('Invalid collaboration response');
  return body;
}

bool _unsupported(DshHttpResponse response) {
  if (response.statusCode == 200 && response.contentType == 'text/html') return true;
  if (!const {404, 405, 501}.contains(response.statusCode)) return false;
  final code = asMap(asMap(tryDecodeJson(response.text))?['error'])?['code'];
  return code == null || code == 'route-not-found' || code == 'not-found';
}

List<CollaborationCleanupItem> _cleanupItems(DshHttpResponse response) {
  final items = asList(_envelope(response)['items']);
  if (items == null) throw const DshProtocolException('Missing collaboration cleanup items');
  return [for (final item in items) CollaborationCleanupItem.fromJson(item)];
}

extension CollaborationApi on DshClient {
  DshConnection get _collaborationConnection {
    final transport = carrier;
    if (transport is DshHttpCarrier) return transport.connection;
    throw const DshRemoteException('unavailable', 'This connection does not offer collaboration');
  }

  Future<List<String>?> collaborationWorkers() async {
    if (carrier is! DshHttpCarrier) return null;
    final response = await _collaborationConnection.get('$_path/workers', followRedirects: false);
    if (_unsupported(response)) return null;
    final agents = _envelope(response)['agents'];
    if (agents is! List || agents.any((id) => id is! String || id.isEmpty)) {
      throw const DshProtocolException('Invalid collaboration worker list');
    }
    return agents.cast<String>();
  }

  Future<List<CollaborationCleanupItem>?> collaborationCleanupPreview(String leadId) async {
    if (carrier is! DshHttpCarrier) return null;
    final response = await _collaborationConnection.get(
      '$_path/cleanup', query: {'leadId': leadId}, followRedirects: false,
    );
    return _unsupported(response) ? null : _cleanupItems(response);
  }

  Future<CollaborationCleanupResult?> cleanupCollaborationWorkspaces(
    String leadId, {
    required String requestId,
    required List<String> taskIds,
  }) async {
    if (carrier is! DshHttpCarrier) return null;
    final response = await _collaborationConnection.postBytes(
      '$_path/cleanup',
      utf8.encode(jsonEncode({'leadId': leadId, 'requestId': requestId, 'taskIds': taskIds})),
      contentType: 'application/json',
      followRedirects: false,
    );
    if (_unsupported(response)) return null;
    final items = _cleanupItems(response);
    if (items.any((item) => item.outcome == null) || items.length != taskIds.length ||
        items.map((item) => item.taskId).toSet().length != taskIds.length ||
        items.any((item) => !taskIds.contains(item.taskId))) {
      throw const DshProtocolException('Host returned different cleanup tasks');
    }
    return CollaborationCleanupResult(items: items);
  }

  /// A missing route is normal on unpatched hosts. A refusal by a host which
  /// recognizes the route (for example, an unknown Lead) is an actionable error.
  Future<CollaborationBoard?> collaborationBoard(String leadId) async {
    if (carrier is! DshHttpCarrier) return null;
    final response = await _collaborationConnection.get(_path, query: {'leadId': leadId}, followRedirects: false);
    if (response.statusCode == 404 || response.statusCode == 405 || response.statusCode == 501) {
      final code = asMap(asMap(tryDecodeJson(response.text))?['error'])?['code'];
      if (code == null || code == 'route-not-found' || code == 'not-found') return null;
    }
    if (response.statusCode == 200 && response.contentType == 'text/html') return null;
    final board = _envelope(response);
    if (board['agents'] is! List || board['tasks'] is! List) {
      throw const DshProtocolException('Missing collaboration board');
    }
    return CollaborationBoard(
      agents: asStringList(board['agents']),
      tasks: [for (final row in asListOrEmpty(board['tasks'])) CollaborationTask.fromJson(row)],
      themes: {
        for (final entry in asMapOrEmpty(board['themes']).entries)
          if (entry.value case final String name) entry.key: name,
      },
    );
  }

  Future<CollaborationTask> createCollaborationTask(
    String leadId, {
    required String requestId,
    required String title,
    required String description,
    required String agent,
    List<String> blockedBy = const [],
    bool write = false,
    String? sourceTaskId,
    String? language,
  }) => _mutateCollaboration({
    'action': 'create',
    'leadId': leadId,
    'requestId': requestId,
    'title': title,
    'description': description,
    'agent': agent,
    'blockedBy': blockedBy,
    'write': write,
    'sourceTaskId': ?sourceTaskId,
    'language': ?language,
  });

  Future<CollaborationTask> updateCollaborationTask(
    String leadId,
    String taskId, {
    required String action,
    required String requestId,
  }) async {
    final task = await _mutateCollaboration({
      'action': action,
      'leadId': leadId,
      'taskId': taskId,
      'requestId': requestId,
    });
    if (task.id != taskId) throw const DshProtocolException('Host returned a different collaboration task');
    return task;
  }

  Future<CollaborationTask> _mutateCollaboration(JsonMap request) async {
    final response = await _collaborationConnection.postBytes(
      _path,
      utf8.encode(jsonEncode(request)),
      contentType: 'application/json',
      followRedirects: false,
    );
    return CollaborationTask.fromJson(_envelope(response)['task']);
  }

  Future<List<CollaborationItem>> collaborationTranscript(String leadId, String taskId) async {
    final response = await _collaborationConnection.get(
      '$_path/transcript',
      query: {'leadId': leadId, 'taskId': taskId},
      followRedirects: false,
    );
    final items = asList(_envelope(response)['items']);
    if (items == null) throw const DshProtocolException('Missing collaboration transcript');
    return [for (final row in items) CollaborationItem.fromJson(row)];
  }
}
