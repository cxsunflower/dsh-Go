/// First-class conversations available on the connected host.
library;

import 'dart:convert';

import 'carrier.dart';
import 'collaboration_api.dart';
import 'connection.dart';
import 'errors.dart';
import 'json.dart';
import 'session_api.dart';

const _path = '/dsh-go/v1/agent-conversations';

String _field(JsonMap row, String key) {
  final value = row[key];
  if (value is String) return value;
  throw DshProtocolException('Missing agent conversation field $key');
}

enum AgentCliAction { install, update, uninstall }

class AgentCliOperationStatus {
  const AgentCliOperationStatus({required this.agent, required this.active, this.action, this.progress});

  final String agent;
  final bool active;
  final AgentCliAction? action;
  final int? progress;

  factory AgentCliOperationStatus.fromJson(JsonMap row) {
    final actionName = asString(row['action']);
    AgentCliAction? parsedAction;
    if (actionName != null) {
      for (final candidate in AgentCliAction.values) {
        if (candidate.name == actionName) {
          parsedAction = candidate;
          break;
        }
      }
    }
    return AgentCliOperationStatus(
      agent: _field(row, 'agent'),
      active: asBool(row['active']) ?? false,
      action: parsedAction,
      progress: asInt(row['progress'])?.clamp(0, 100),
    );
  }
}

class AgentCliManagement {
  const AgentCliManagement({required this.managed, this.version, this.actions = const {}});

  final bool managed;
  final String? version;
  final Set<AgentCliAction> actions;

  factory AgentCliManagement.fromJson(JsonMap row) {
    final names = asStringList(row['actions']);
    return AgentCliManagement(
      managed: asBool(row['managed']) ?? false,
      version: asString(row['version']),
      actions: {
        for (final action in AgentCliAction.values)
          if (names.contains(action.name)) action,
      },
    );
  }
}

class AgentConversationAgent {
  const AgentConversationAgent({
    required this.id,
    this.models = const [],
    this.model,
    this.theme,
    this.chat = true,
    this.cli = false,
    this.installed = true,
    this.enabled = true,
    this.binary,
    this.permissionModes = const [],
    this.commandPreviews = const {},
    this.cliManagement,
  });
  final String id;
  final List<String> models;
  final String? model, theme;
  final bool chat, cli;
  final bool installed, enabled;
  final String? binary;
  final List<String> permissionModes;
  final Map<String, String> commandPreviews;
  final AgentCliManagement? cliManagement;

  factory AgentConversationAgent.fromJson(Object? value) {
    final row = asMapOrEmpty(value);
    return AgentConversationAgent(
      id: _field(row, 'id'),
      models: asStringList(row['models']),
      model: asString(row['model']),
      theme: asString(row['theme']),
      chat: row['chat'] == true,
      cli: row['cli'] == true,
      installed: asBool(row['installed']) ?? true,
      enabled: asBool(row['enabled']) ?? true,
      binary: asString(row['binary']),
      permissionModes: asStringList(row['permissionModes']),
      commandPreviews: {
        for (final entry in asMapOrEmpty(row['commandPreviews']).entries)
          if (entry.value case final String preview) entry.key: preview,
      },
      cliManagement: switch (row['cliManagement']) {
        final JsonMap management => AgentCliManagement.fromJson(management),
        _ => null,
      },
    );
  }
}

class AgentVendorPreference {
  const AgentVendorPreference({required this.enabled, required this.surface, this.permissionMode = 'default'});

  final bool enabled;
  final String surface, permissionMode;

  factory AgentVendorPreference.fromJson(Object? value) {
    final row = asMapOrEmpty(value);
    final enabled = asBool(row['enabled']);
    if (enabled == null) throw const DshProtocolException('Missing agent vendor enabled flag');
    return AgentVendorPreference(
      enabled: enabled,
      surface: _field(row, 'surface'),
      permissionMode: _field(row, 'permissionMode'),
    );
  }

  JsonMap toJson() => {'enabled': enabled, 'surface': surface, 'permissionMode': permissionMode};
}

class AgentVendorSettings {
  const AgentVendorSettings({this.defaultAgentId = 'dsh', this.defaultSurface = 'chat', this.vendors = const {}});

  final String defaultAgentId, defaultSurface;
  final Map<String, AgentVendorPreference> vendors;

  factory AgentVendorSettings.fromJson(Object? value) {
    final row = asMapOrEmpty(value);
    final vendors = asMap(row['vendors']);
    if (vendors == null) throw const DshProtocolException('Missing agent vendor preferences');
    return AgentVendorSettings(
      defaultAgentId: _field(row, 'defaultAgentId'),
      defaultSurface: _field(row, 'defaultSurface'),
      vendors: vendors.map((key, value) => MapEntry(key, AgentVendorPreference.fromJson(value))),
    );
  }

  JsonMap toJson() => {
    'defaultAgentId': defaultAgentId,
    'defaultSurface': defaultSurface,
    'vendors': vendors.map((key, value) => MapEntry(key, value.toJson())),
  };
}

class AgentConversation {
  const AgentConversation({
    required this.id,
    required this.agent,
    required this.title,
    this.customTitle,
    required this.cwd,
    required this.status,
    required this.updatedAt,
    this.model,
    this.theme,
    this.nativeId,
    this.ownerSessionId,
    this.terminalId,
    this.leadId,
    this.taskId,
    this.lastMessage,
    this.canResume = false,
    this.pinned = false,
    this.archived = false,
  });
  final String id, agent, title, cwd, status;
  final String? customTitle;
  final DateTime updatedAt;
  final String? model, theme, nativeId, ownerSessionId, terminalId, leadId, taskId, lastMessage;
  final bool canResume, pinned, archived;

  factory AgentConversation.fromJson(Object? value) {
    final row = asMapOrEmpty(value);
    final updated = DateTime.tryParse(_field(row, 'updatedAt'));
    if (updated == null) throw const DshProtocolException('Invalid conversation timestamp');
    return AgentConversation(
      id: _field(row, 'id'),
      agent: _field(row, 'agent'),
      title: _field(row, 'title'),
      customTitle: asString(row['customTitle']),
      cwd: _field(row, 'cwd'),
      status: _field(row, 'status'),
      updatedAt: updated.toUtc(),
      model: asString(row['model']),
      theme: asString(row['theme']),
      nativeId: asString(row['nativeId']),
      ownerSessionId: asString(row['ownerSessionId']),
      terminalId: asString(row['terminalId']),
      leadId: asString(row['leadId']),
      taskId: asString(row['taskId']),
      lastMessage: asString(row['lastMessage']),
      canResume: row['canResume'] == true,
      pinned: row['pinned'] == true,
      archived: row['archived'] == true,
    );
  }

  JsonMap toJson() => {
    'id': id,
    'agent': agent,
    'title': title,
    'customTitle': ?customTitle,
    'cwd': cwd,
    'status': status,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    'model': ?model,
    'theme': ?theme,
    'nativeId': ?nativeId,
    'ownerSessionId': ?ownerSessionId,
    'terminalId': ?terminalId,
    'leadId': ?leadId,
    'taskId': ?taskId,
    'lastMessage': ?lastMessage,
    'canResume': canResume,
    'pinned': pinned,
    'archived': archived,
  };
}

class AgentConversationPage {
  const AgentConversationPage({required this.conversations, this.nextCursor});
  final List<AgentConversation> conversations;
  final String? nextCursor;
}

JsonMap _envelope(DshHttpResponse response) {
  final body = response.contentType == 'application/json' ? asMap(tryDecodeJson(response.text)) : null;
  if (response.statusCode < 200 || response.statusCode >= 300) {
    final error = asMap(body?['error']);
    if (error?['code'] is String) throw DshRemoteException.fromJson(error!);
    throw DshHttpException(response.statusCode, 'Agent conversation request failed');
  }
  if (body == null || body['version'] != 1) throw const DshProtocolException('Invalid agent conversation response');
  return body;
}

List<dynamic> _rows(JsonMap body, String key) {
  final rows = asList(body[key]);
  if (rows == null) throw DshProtocolException('Missing $key in agent conversation response');
  return rows;
}

bool _legacyRoute(DshHttpResponse response) {
  if (const {404, 405, 501}.contains(response.statusCode)) {
    final code = asMap(asMap(tryDecodeJson(response.text))?['error'])?['code'];
    if (code == null || code == 'not-found' || code == 'route-not-found') return true;
  }
  return response.statusCode == 200 && response.contentType == 'text/html';
}

extension AgentConversationsApi on DshClient {
  DshConnection get _host {
    final transport = carrier;
    if (transport is DshHttpCarrier) return transport.connection;
    throw const DshRemoteException('unavailable', 'Host does not support agent conversations');
  }

  Future<List<AgentConversationAgent>?> agentConversationCatalog() async {
    if (carrier is! DshHttpCarrier) return null;
    final response = await _host.get('$_path/catalog', followRedirects: false);
    if (_legacyRoute(response)) return null;
    return _rows(_envelope(response), 'agents').map(AgentConversationAgent.fromJson).toList();
  }

  Future<AgentVendorSettings?> agentVendorSettings() async {
    if (carrier is! DshHttpCarrier) return null;
    final response = await _host.get('$_path/settings', followRedirects: false);
    if (_legacyRoute(response)) return null;
    return AgentVendorSettings.fromJson(_envelope(response)['settings']);
  }

  Future<void> manageAgentCli(String agent, AgentCliAction action) async {
    final response = await _host.postBytes(
      '$_path/cli',
      utf8.encode(jsonEncode({'agent': agent, 'action': action.name})),
      contentType: 'application/json',
      followRedirects: false,
      timeout: const Duration(minutes: 11),
    );
    if (_legacyRoute(response)) {
      throw const DshRemoteException('agent-cli-action-unavailable', 'This host does not support CLI management');
    }
    final data = _envelope(response);
    if (data['agent'] != agent) throw const DshProtocolException('Host returned another agent');
  }

  Future<AgentCliOperationStatus?> agentCliStatus(String agent) async {
    if (carrier is! DshHttpCarrier) return null;
    final response = await _host.get('$_path/cli', query: {'agent': agent}, followRedirects: false);
    if (_legacyRoute(response)) return null;
    final data = _envelope(response);
    if (data['agent'] != agent) throw const DshProtocolException('Host returned another agent');
    return AgentCliOperationStatus.fromJson(data);
  }

  Future<AgentVendorSettings?> saveAgentVendorSettings(AgentVendorSettings settings) async {
    if (carrier is! DshHttpCarrier) return null;
    final response = await _host.postBytes(
      '$_path/settings',
      utf8.encode(jsonEncode(settings.toJson())),
      contentType: 'application/json',
      followRedirects: false,
    );
    if (_legacyRoute(response)) return null;
    return AgentVendorSettings.fromJson(_envelope(response)['settings']);
  }

  Future<AgentConversationPage> agentConversationHistory({
    String? cwd,
    String scope = 'workspace',
    String? agent,
    String? query,
    String? cursor,
    bool archived = false,
  }) => agentConversations(cwd: cwd, scope: scope, agent: agent, query: query, cursor: cursor, archived: archived);

  /// Open conversations are returned with pinned entries first. Set
  /// [archived] to read only archived external conversations.
  Future<AgentConversationPage> agentConversations({
    String? cwd,
    String scope = 'workspace',
    String? agent,
    String? query,
    String? cursor,
    bool archived = false,
  }) async {
    final response = await _host.get(
      _path,
      query: {
        'cwd': ?cwd,
        'scope': scope,
        'agent': ?agent,
        'query': ?query,
        'cursor': ?cursor,
        if (archived) 'archived': 'true',
      },
      followRedirects: false,
    );
    final data = _envelope(response);
    if (archived && data['archived'] != true) {
      throw const DshRemoteException(
        'agent-conversation-management-unavailable',
        'This host does not support archived agent conversations',
      );
    }
    return AgentConversationPage(
      conversations: _rows(data, 'conversations').map(AgentConversation.fromJson).toList(),
      nextCursor: asString(data['nextCursor']),
    );
  }

  Future<AgentConversation> createAgentConversation({
    required String requestId,
    required String agent,
    String? cwd,
    String? workspaceId,
    String? model,
    String surface = 'chat',
    String? prompt,
    String? permissionMode,
  }) async {
    final row = await _mutate({
      'op': 'create',
      'requestId': requestId,
      'agent': agent,
      'cwd': ?cwd,
      'workspaceId': ?workspaceId,
      'model': ?model,
      'surface': surface,
      'prompt': ?prompt,
      'permissionMode': ?permissionMode,
    });
    if (row.agent != agent) throw const DshProtocolException('Host returned another agent');
    return row;
  }

  Future<AgentConversation> resumeAgentConversation(
    String id, {
    required String requestId,
    String surface = 'chat',
    bool restart = false,
  }) async {
    final row = await _mutate({
      'op': 'resume',
      'id': id,
      'requestId': requestId,
      'surface': surface,
      if (restart) 'restart': true,
    });
    if (row.id != id) throw const DshProtocolException('Host returned another conversation');
    return row;
  }

  /// Updates external conversation metadata on a host with the
  /// `agent-conversation-management` capability. The host may return the
  /// canonical conversation ID if [id] was an earlier alias.
  Future<AgentConversation> updateAgentConversation(
    String id, {
    String? title,
    bool? pinned,
    bool? archived,
    required String requestId,
  }) => _mutate({
    'op': 'update',
    'id': id,
    'requestId': requestId,
    'title': ?title,
    'pinned': ?pinned,
    'archived': ?archived,
  });

  Future<void> deleteAgentConversation(String id, {required String requestId}) async {
    final res = await _host.postBytes(
      _path,
      utf8.encode(jsonEncode({'op': 'delete', 'id': id, 'requestId': requestId})),
      contentType: 'application/json',
      followRedirects: false,
    );
    final data = _envelope(res);
    if (data['id'] != id) throw const DshProtocolException('Host returned another conversation');
  }

  Future<AgentConversation> _mutate(JsonMap body) async {
    final res = await _host.postBytes(
      _path,
      utf8.encode(jsonEncode(body)),
      contentType: 'application/json',
      followRedirects: false,
    );
    return AgentConversation.fromJson(_envelope(res)['conversation']);
  }

  Future<List<CollaborationItem>> agentConversationTranscript(String id) async {
    final res = await _host.get('$_path/transcript', query: {'id': id}, followRedirects: false);
    return _rows(_envelope(res), 'items').map(CollaborationItem.fromJson).toList();
  }
}
