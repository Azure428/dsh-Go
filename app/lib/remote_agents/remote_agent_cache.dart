// [custom:remote-agents]
// Lightweight disk-backed Stale-While-Revalidate (SWR) cache for remote Codex,
// Antigravity, and local PRoot Codex catalogs, quotas, models, and recent chats.
// Allows instant 0ms UI hydration across cold launches and host reconnects.

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'remote_agent_models.dart';

const String _kCatalogPrefix = 'remote_agents.cache.v1.catalog.';
const String _kQuotaPrefix = 'remote_agents.cache.v1.quota.';
const String _kModelsPrefix = 'remote_agents.cache.v1.models.';
const String _kChatPrefix = 'remote_agents.cache.v1.chat.';
const String _kChatIndexKey = 'remote_agents.cache.v1.chat_index';

const int _kMaxDiskCachedChats = 5;
const int _kMaxDiskCachedConversations = 60;
const int _kMaxDiskCachedEntries = 24;
const int _kMaxDiskToolOutputChars = 600;
const int _kMaxDiskReasoningChars = 1200;

class DiskCachedCatalog {
  const DiskCachedCatalog({
    required this.workspaces,
    required this.conversations,
  });

  final List<RemoteAgentWorkspace> workspaces;
  final List<RemoteAgentConversation> conversations;
}

class DiskCachedChat {
  const DiskCachedChat({
    required this.conversation,
    required this.entries,
    required this.hasMoreHistory,
    required this.oldestSeq,
    this.selectedModel,
    this.permissionPreset,
    this.currentModeId,
  });

  final RemoteAgentConversation conversation;
  final List<RemoteChatEntry> entries;
  final bool hasMoreHistory;
  final int? oldestSeq;
  final RemoteModelSelection? selectedModel;
  final String? permissionPreset;
  final String? currentModeId;
}

class RemoteAgentDiskCache {
  const RemoteAgentDiskCache._();

  static String _safeKey(String raw) => base64Url.encode(utf8.encode(raw)).replaceAll('=', '');

  static Future<DiskCachedCatalog?> readCatalog(String scopeKey) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('$_kCatalogPrefix${_safeKey(scopeKey)}');
      if (raw == null || raw.isEmpty) return null;
      final map = jsonDecode(raw);
      if (map is! Map) return null;
      final wsList = <RemoteAgentWorkspace>[];
      if (map['workspaces'] is List) {
        for (final item in map['workspaces'] as List) {
          if (item is Map && item['path'] is String && item['name'] is String) {
            wsList.add(
              RemoteAgentWorkspace(
                path: item['path'] as String,
                name: item['name'] as String,
                updatedAtMs: (item['updatedAtMs'] as num?)?.toInt() ?? 0,
              ),
            );
          }
        }
      }
      final convList = <RemoteAgentConversation>[];
      if (map['conversations'] is List) {
        for (final item in map['conversations'] as List) {
          final conv = _decodeConversation(item);
          if (conv != null) convList.add(conv);
        }
      }
      if (wsList.isEmpty && convList.isEmpty) return null;
      return DiskCachedCatalog(workspaces: wsList, conversations: convList);
    } catch (_) {
      return null;
    }
  }

  static Future<void> writeCatalog(
    String scopeKey, {
    required List<RemoteAgentWorkspace> workspaces,
    required List<RemoteAgentConversation> conversations,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final payload = <String, Object?>{
        'savedAtMs': DateTime.now().millisecondsSinceEpoch,
        'workspaces': [
          for (final w in workspaces.take(40))
            {'path': w.path, 'name': w.name, 'updatedAtMs': w.updatedAtMs},
        ],
        'conversations': [
          for (final c in conversations.take(_kMaxDiskCachedConversations)) _encodeConversation(c),
        ],
      };
      await prefs.setString('$_kCatalogPrefix${_safeKey(scopeKey)}', jsonEncode(payload));
    } catch (_) {}
  }

  static Future<RemoteQuotaSnapshot?> readQuota(String scopeKey) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('$_kQuotaPrefix${_safeKey(scopeKey)}');
      if (raw == null || raw.isEmpty) return null;
      final map = jsonDecode(raw);
      if (map is! Map) return null;
      final groups = <RemoteQuotaGroup>[];
      if (map['groups'] is List) {
        for (final g in map['groups'] as List) {
          if (g is! Map || g['name'] is! String) continue;
          groups.add(
            RemoteQuotaGroup(
              name: g['name'] as String,
              description: g['description'] as String?,
              fiveHour: _decodeWindow(g['fiveHour']),
              weekly: _decodeWindow(g['weekly']),
            ),
          );
        }
      }
      final fetchedMs = (map['fetchedAtMs'] as num?)?.toInt();
      return RemoteQuotaSnapshot(
        kind: _decodeKind(map['kind']),
        planType: map['planType'] as String?,
        description: map['description'] as String?,
        groups: groups,
        unsupported: map['unsupported'] == true,
        fetchedAt: fetchedMs != null ? DateTime.fromMillisecondsSinceEpoch(fetchedMs) : null,
      );
    } catch (_) {
      return null;
    }
  }

  static Future<void> writeQuota(String scopeKey, RemoteQuotaSnapshot snap) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final payload = <String, Object?>{
        'kind': snap.kind.name,
        'planType': snap.planType,
        'description': snap.description,
        'unsupported': snap.unsupported,
        'fetchedAtMs': snap.fetchedAt?.millisecondsSinceEpoch,
        'groups': [
          for (final g in snap.groups)
            {
              'name': g.name,
              'description': g.description,
              'fiveHour': _encodeWindow(g.fiveHour),
              'weekly': _encodeWindow(g.weekly),
            },
        ],
      };
      await prefs.setString('$_kQuotaPrefix${_safeKey(scopeKey)}', jsonEncode(payload));
    } catch (_) {}
  }

  static Future<List<RemoteModelOption>> readModels(String scopeKey) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('$_kModelsPrefix${_safeKey(scopeKey)}');
      if (raw == null || raw.isEmpty) return const [];
      final list = jsonDecode(raw);
      if (list is! List) return const [];
      final models = <RemoteModelOption>[];
      for (final item in list) {
        if (item is! Map || item['id'] is! String || item['name'] is! String) continue;
        final efforts = <RemoteEffortOption>[];
        if (item['efforts'] is List) {
          for (final e in item['efforts'] as List) {
            if (e is Map && e['id'] is String && e['label'] is String) {
              efforts.add(
                RemoteEffortOption(
                  id: e['id'] as String,
                  label: e['label'] as String,
                  description: e['description'] as String?,
                ),
              );
            }
          }
        }
        models.add(
          RemoteModelOption(
            id: item['id'] as String,
            name: item['name'] as String,
            description: item['description'] as String?,
            isDefault: item['isDefault'] == true,
            efforts: efforts,
            defaultEffort: item['defaultEffort'] as String?,
          ),
        );
      }
      return models;
    } catch (_) {
      return const [];
    }
  }

  static Future<void> writeModels(String scopeKey, List<RemoteModelOption> models) async {
    if (models.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final payload = [
        for (final m in models)
          {
            'id': m.id,
            'name': m.name,
            'description': m.description,
            'isDefault': m.isDefault,
            'defaultEffort': m.defaultEffort,
            'efforts': [
              for (final e in m.efforts)
                {'id': e.id, 'label': e.label, 'description': e.description},
            ],
          },
      ];
      await prefs.setString('$_kModelsPrefix${_safeKey(scopeKey)}', jsonEncode(payload));
    } catch (_) {}
  }

  static Future<DiskCachedChat?> readChat(String sessionKey) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('$_kChatPrefix${_safeKey(sessionKey)}');
      if (raw == null || raw.isEmpty) return null;
      final map = jsonDecode(raw);
      if (map is! Map) return null;
      final conv = _decodeConversation(map['conversation']);
      if (conv == null) return null;
      final entries = <RemoteChatEntry>[];
      if (map['entries'] is List) {
        for (final item in map['entries'] as List) {
          final e = _decodeEntry(item);
          if (e != null) entries.add(e);
        }
      }
      RemoteModelSelection? sel;
      if (map['selectedModel'] is Map) {
        final sm = map['selectedModel'] as Map;
        if (sm['modelId'] is String) {
          sel = RemoteModelSelection(
            modelId: sm['modelId'] as String,
            modelName: sm['modelName'] as String?,
            reasoningEffort: sm['reasoningEffort'] as String?,
          );
        }
      }
      return DiskCachedChat(
        conversation: conv,
        entries: entries,
        hasMoreHistory: map['hasMoreHistory'] == true,
        oldestSeq: (map['oldestSeq'] as num?)?.toInt(),
        selectedModel: sel,
        permissionPreset: map['permissionPreset'] as String?,
        currentModeId: map['currentModeId'] as String?,
      );
    } catch (_) {
      return null;
    }
  }

  static Future<void> writeChat(String sessionKey, DiskCachedChat chat) async {
    if (chat.entries.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final safe = _safeKey(sessionKey);
      final tail = chat.entries.length > _kMaxDiskCachedEntries
          ? chat.entries.sublist(chat.entries.length - _kMaxDiskCachedEntries)
          : chat.entries;
      final payload = <String, Object?>{
        'savedAtMs': DateTime.now().millisecondsSinceEpoch,
        'conversation': _encodeConversation(chat.conversation),
        'hasMoreHistory': chat.hasMoreHistory || chat.entries.length > tail.length,
        'oldestSeq': chat.oldestSeq,
        'permissionPreset': chat.permissionPreset,
        'currentModeId': chat.currentModeId,
        'selectedModel': chat.selectedModel == null
            ? null
            : {
                'modelId': chat.selectedModel!.modelId,
                'modelName': chat.selectedModel!.modelName,
                'reasoningEffort': chat.selectedModel!.reasoningEffort,
              },
        'entries': [for (final e in tail) _encodeEntry(e)],
      };
      await prefs.setString('$_kChatPrefix$safe', jsonEncode(payload));

      // Maintain bounded LRU index so SharedPreferences never bloats.
      final idx = List<String>.of(prefs.getStringList(_kChatIndexKey) ?? const []);
      idx.remove(safe);
      idx.add(safe);
      while (idx.length > _kMaxDiskCachedChats) {
        final evicted = idx.removeAt(0);
        await prefs.remove('$_kChatPrefix$evicted');
      }
      await prefs.setStringList(_kChatIndexKey, idx);
    } catch (_) {}
  }

  static RemoteAgentKind _decodeKind(Object? raw) => switch (raw) {
    'codex' => RemoteAgentKind.codex,
    'antigravity' => RemoteAgentKind.antigravity,
    _ => RemoteAgentKind.dsh,
  };

  static Map<String, Object?> _encodeConversation(RemoteAgentConversation c) => {
    'id': c.id,
    'kind': c.kind.name,
    'title': c.title,
    'cwd': c.cwd,
    'preview': c.preview,
    'model': c.model,
    'status': c.status,
    'updatedAtMs': c.updatedAtMs,
    'backendId': c.backendId,
    'pinned': c.pinned,
  };

  static RemoteAgentConversation? _decodeConversation(Object? raw) {
    if (raw is! Map || raw['id'] is! String || raw['title'] is! String) return null;
    return RemoteAgentConversation(
      id: raw['id'] as String,
      kind: _decodeKind(raw['kind']),
      title: raw['title'] as String,
      cwd: raw['cwd'] as String?,
      preview: raw['preview'] as String?,
      model: raw['model'] as String?,
      status: (raw['status'] as String?) ?? 'idle',
      updatedAtMs: (raw['updatedAtMs'] as num?)?.toInt() ?? 0,
      backendId: raw['backendId'] as String?,
      pinned: raw['pinned'] == true,
    );
  }

  static Map<String, Object?>? _encodeWindow(RemoteQuotaWindow? w) {
    if (w == null) return null;
    return {
      'id': w.id,
      'label': w.label,
      'windowType': w.windowType,
      'remainingPercent': w.remainingPercent,
      'resetsAtMs': w.resetsAt?.millisecondsSinceEpoch,
      'disabled': w.disabled,
      'description': w.description,
    };
  }

  static RemoteQuotaWindow? _decodeWindow(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'] as String?;
    final label = raw['label'] as String?;
    final windowType = raw['windowType'] as String?;
    if (id == null || label == null || windowType == null) return null;
    final resetsMs = (raw['resetsAtMs'] as num?)?.toInt();
    return RemoteQuotaWindow(
      id: id,
      label: label,
      windowType: windowType,
      remainingPercent: (raw['remainingPercent'] as num?)?.toInt(),
      resetsAt: resetsMs != null ? DateTime.fromMillisecondsSinceEpoch(resetsMs) : null,
      disabled: raw['disabled'] == true,
      description: raw['description'] as String?,
    );
  }

  static String _truncate(String s, int maxLen) => s.length <= maxLen ? s : '${s.substring(0, maxLen)}…';

  static Map<String, Object?> _encodeEntry(RemoteChatEntry e) => {
    'id': e.id,
    'role': e.role.name,
    'text': e.text,
    'reasoning': _truncate(e.reasoning, _kMaxDiskReasoningChars),
    'seq': e.seq,
    'filePaths': e.filePaths.take(8).toList(),
    'tools': [
      for (final t in e.tools.take(16))
        {
          'id': t.id,
          'name': t.name,
          'output': t.output == null ? null : _truncate(t.output!, _kMaxDiskToolOutputChars),
          'status': t.status,
          'filePaths': t.filePaths.take(6).toList(),
          'remoteDetailId': t.remoteDetailId,
        },
    ],
  };

  static RemoteChatEntry? _decodeEntry(Object? raw) {
    if (raw is! Map || raw['id'] is! String) return null;
    final role = switch (raw['role']) {
      'user' => RemoteMessageRole.user,
      'error' => RemoteMessageRole.error,
      'system' => RemoteMessageRole.system,
      _ => RemoteMessageRole.assistant,
    };
    final tools = <RemoteToolStep>[];
    if (raw['tools'] is List) {
      for (final t in raw['tools'] as List) {
        if (t is Map && t['id'] is String && t['name'] is String) {
          tools.add(
            RemoteToolStep(
              id: t['id'] as String,
              name: t['name'] as String,
              output: t['output'] as String?,
              status: (t['status'] as String?) ?? 'completed',
              filePaths: [
                if (t['filePaths'] is List)
                  for (final p in t['filePaths'] as List)
                    if (p is String) p,
              ],
              remoteDetailId: t['remoteDetailId'] as String?,
            ),
          );
        }
      }
    }
    return RemoteChatEntry(
      id: raw['id'] as String,
      role: role,
      text: (raw['text'] as String?) ?? '',
      reasoning: (raw['reasoning'] as String?) ?? '',
      streaming: false,
      seq: (raw['seq'] as num?)?.toInt(),
      tools: tools,
      filePaths: [
        if (raw['filePaths'] is List)
          for (final p in raw['filePaths'] as List)
            if (p is String) p,
      ],
    );
  }
}
