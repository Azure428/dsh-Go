// [custom:remote-agents]
// Shared parser for ds-harness-remote's wrapped sessionHistory events
// (`{ type: "event", event: { type, seq, time, data }, view? }`), used by both
// Codex (`dsh/sessionHistory` -> `records`) and Antigravity (`dsh/sessionHistory` -> `events`).

import 'dart:convert';

import 'remote_agent_models.dart';

/// Parsed output of a `dsh/sessionHistory` page.
class ParsedHistoryPage {
  const ParsedHistoryPage({
    required this.entries,
    this.oldestSeq,
  });

  final List<RemoteChatEntry> entries;
  final int? oldestSeq;
}

/// Projects wrapped `ds-harness-remote` history records/events into rendered [RemoteChatEntry] items.
ParsedHistoryPage projectWrappedHistoryEvents(String scopePrefix, List rawEvents) {
  final entries = <RemoteChatEntry>[];
  final toolIndexByCallId = <String, ({int entryIdx, int toolIdx})>{};
  int? oldestSeq;

  int ensureAssistantEntry(String idHint, int? seq) {
    if (entries.isNotEmpty && entries.last.role == RemoteMessageRole.assistant) {
      return entries.length - 1;
    }
    entries.add(RemoteChatEntry(id: '$scopePrefix:a:$idHint', role: RemoteMessageRole.assistant, seq: seq));
    return entries.length - 1;
  }

  for (var i = 0; i < rawEvents.length; i++) {
    final raw = rawEvents[i];
    if (raw is! Map) continue;

    // Unwrap `{ type: "event", event: { type, seq, time, data }, view? }`.
    final ev = raw['event'] is Map ? (raw['event'] as Map) : raw;
    final seq = _intVal(ev['seq']);
    if (seq != null && (oldestSeq == null || seq < oldestSeq)) {
      oldestSeq = seq;
    }
    final type = _str(ev['type']) ?? '';
    final payload = ev['data'] is Map ? (ev['data'] as Map) : ev;

    if (type == 'message' || type == 'user/message' || type == 'assistant/message') {
      final msg = payload['message'] is Map ? (payload['message'] as Map) : payload;
      final role = _str(msg['role']) ?? (type.startsWith('user') ? 'user' : 'assistant');
      final extracted = _extractContentParts(msg['content']);
      final paths = extractRemoteFilePaths(extracted.text);

      if (role == 'user') {
        if (extracted.text.isNotEmpty || extracted.images.isNotEmpty) {
          entries.add(
            RemoteChatEntry(
              id: '$scopePrefix:u:${_str(msg['id']) ?? seq ?? i}',
              role: RemoteMessageRole.user,
              seq: seq,
              text: extracted.text,
              images: extracted.images,
              filePaths: paths,
            ),
          );
        }
      } else {
        if (extracted.text.isNotEmpty || extracted.reasoning.isNotEmpty || extracted.images.isNotEmpty) {
          final idx = ensureAssistantEntry('${_str(msg['id']) ?? seq ?? i}', seq);
          final cur = entries[idx];
          entries[idx] = cur.copyWith(
            text: _joinBlocks(cur.text, extracted.text),
            reasoning: _joinBlocks(cur.reasoning, extracted.reasoning),
            images: extracted.images.isEmpty ? cur.images : [...cur.images, ...extracted.images],
            filePaths: _mergePaths(cur.filePaths, paths),
          );
        }
      }
    } else if (type == 'tool/call') {
      final callId = _str(payload['callId']) ?? _str(payload['toolCallId']) ?? 'tool-${seq ?? i}';
      final rawName = _str(payload['name']) ?? _str(payload['toolName']) ?? '工具调用';
      final argsStr = _str(payload['arguments']);
      final parsedArgs = _tryParseJsonMap(argsStr);
      final displayName = _friendlyToolName(rawName, parsedArgs);
      final argPaths = _extractPathsFromArgs(parsedArgs);
      final rawStatus = _str(payload['status']);
      final status = rawStatus == 'failed' ? 'failed' : 'completed';

      final idx = ensureAssistantEntry('t${seq ?? i}', seq);
      final cur = entries[idx];
      final step = RemoteToolStep(
        id: callId,
        name: displayName,
        inputSummary: argsStr,
        status: status,
        filePaths: argPaths,
      );
      final tools = [...cur.tools, step];
      entries[idx] = cur.copyWith(
        tools: tools,
        filePaths: _mergePaths(cur.filePaths, argPaths),
      );
      toolIndexByCallId[callId] = (entryIdx: idx, toolIdx: tools.length - 1);
    } else if (type == 'tool/result') {
      final msg = payload['message'] is Map ? (payload['message'] as Map) : payload;
      final source = msg['source'] is Map ? (msg['source'] as Map) : null;
      final fallbackCallId = _str(payload['callId']) ?? _str(source?['callId']);
      final remoteDetail = payload['remoteDetail'] is Map ? (payload['remoteDetail'] as Map) : null;
      final detailId = _str(remoteDetail?['detailId']);
      final content = msg['content'];
      if (content is List) {
        var matchedToolBlock = false;
        for (final block in content) {
          if (block is! Map) continue;
          if (_str(block['type']) != 'tool-result' && block['toolCallId'] == null) continue;
          matchedToolBlock = true;
          final callId = _str(block['toolCallId']) ?? fallbackCallId;
          final loc = callId == null ? null : toolIndexByCallId[callId];
          final blockParts = _extractContentParts(block['content']);
          final blockDetail = block['remoteDetail'] is Map ? _str((block['remoteDetail'] as Map)['detailId']) : null;
          final effectiveDetailId = blockDetail ?? detailId;
          final isErr = block['isError'] == true || payload['isError'] == true || msg['isError'] == true;
          final outPaths = extractRemoteFilePaths(blockParts.text);

          if (loc != null) {
            final cur = entries[loc.entryIdx];
            final updatedTools = [...cur.tools];
            final existingTool = updatedTools[loc.toolIdx];
            updatedTools[loc.toolIdx] = existingTool.copyWith(
              output: blockParts.text.isNotEmpty ? blockParts.text : existingTool.output,
              status: isErr ? 'failed' : 'completed',
              remoteDetailId: effectiveDetailId ?? existingTool.remoteDetailId,
              filePaths: _mergePaths(existingTool.filePaths, outPaths),
            );
            entries[loc.entryIdx] = cur.copyWith(
              tools: updatedTools,
              images: blockParts.images.isEmpty ? cur.images : [...cur.images, ...blockParts.images],
              filePaths: _mergePaths(cur.filePaths, outPaths),
            );
          } else if (blockParts.images.isNotEmpty) {
            final idx = ensureAssistantEntry('img${seq ?? i}', seq);
            final cur = entries[idx];
            entries[idx] = cur.copyWith(images: [...cur.images, ...blockParts.images]);
          }
        }
        // Preview-replaced `tool/result` records store flat `{ type: "text" }` blocks
        // with `message.source.callId` and top-level `remoteDetail.detailId`.
        if (!matchedToolBlock && fallbackCallId != null) {
          final loc = toolIndexByCallId[fallbackCallId];
          if (loc != null) {
            final parts = _extractContentParts(content);
            final isErr = payload['isError'] == true || msg['isError'] == true;
            final cur = entries[loc.entryIdx];
            final updatedTools = [...cur.tools];
            final existingTool = updatedTools[loc.toolIdx];
            updatedTools[loc.toolIdx] = existingTool.copyWith(
              output: detailId != null
                  ? (existingTool.output ?? '输出较长，已折叠预览')
                  : (parts.text.isNotEmpty ? parts.text : existingTool.output),
              status: isErr ? 'failed' : 'completed',
              remoteDetailId: detailId ?? existingTool.remoteDetailId,
            );
            entries[loc.entryIdx] = cur.copyWith(tools: updatedTools);
          }
        }
      }
    } else if (type == 'error' || type == 'turn/error') {
      final msg = _str(payload['message']) ?? _str(payload['error']) ?? '执行出错';
      entries.add(RemoteChatEntry(id: '$scopePrefix:err:${seq ?? i}', role: RemoteMessageRole.error, seq: seq, text: msg));
    }
  }

  return ParsedHistoryPage(entries: entries, oldestSeq: oldestSeq);
}

({String text, String reasoning, List<RemoteChatImage> images}) _extractContentParts(Object? content) {
  if (content is String) {
    return (text: content, reasoning: '', images: const []);
  }
  if (content is! List) {
    return (text: '', reasoning: '', images: const []);
  }
  final textBuf = StringBuffer();
  final reasonBuf = StringBuffer();
  final images = <RemoteChatImage>[];

  for (final item in content) {
    if (item is String) {
      if (textBuf.isNotEmpty) textBuf.writeln();
      textBuf.write(item);
    } else if (item is Map) {
      final t = _str(item['type']);
      if (t == 'image' || t == 'image_url' || t == 'localImage') {
        final img = _extractImageBlock(item);
        if (img != null) images.add(img);
        continue;
      }
      final txt = _str(item['text']);
      if (txt == null || txt.isEmpty) continue;
      if (t == 'reasoning' || t == 'thinking') {
        if (reasonBuf.isNotEmpty) reasonBuf.writeln();
        reasonBuf.write(txt);
      } else if (t == 'text' || t == null) {
        if (textBuf.isNotEmpty) textBuf.writeln();
        textBuf.write(txt);
      }
    }
  }
  return (text: textBuf.toString().trim(), reasoning: reasonBuf.toString().trim(), images: images);
}

RemoteChatImage? _extractImageBlock(Map item) {
  final attachment = item['attachment'] is Map ? (item['attachment'] as Map) : null;
  final attachmentId = _str(attachment?['id']) ?? _str(item['attachmentId']);
  final mime = _str(attachment?['mimeType']) ?? _str(item['mimeType']) ?? _str(item['mediaType']);
  var base64Data = _str(item['data']);
  if (base64Data == null && item['source'] is Map) {
    base64Data = _str((item['source'] as Map)['data']);
  }
  final path = _str(item['path']);
  var url = _str(item['url']);
  if (url == null && item['image_url'] is Map) {
    url = _str((item['image_url'] as Map)['url']);
  }
  // Parse data URL `data:image/png;base64,...` directly into base64Data.
  if (url != null && url.startsWith('data:')) {
    final comma = url.indexOf(',');
    if (comma > 0 && url.substring(0, comma).contains('base64')) {
      base64Data = url.substring(comma + 1);
      url = null;
    }
  }
  if (attachmentId == null && base64Data == null && path == null && url == null) {
    return null;
  }
  return RemoteChatImage(
    attachmentId: attachmentId,
    mimeType: mime,
    base64Data: base64Data,
    path: path,
    url: url,
  );
}

Map<String, Object?>? _tryParseJsonMap(String? raw) {
  if (raw == null || raw.isEmpty) return null;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map) return Map<String, Object?>.from(decoded);
  } catch (_) {}
  return null;
}

String _friendlyToolName(String rawName, Map<String, Object?>? args) {
  if (rawName == 'codex.command') {
    final cmd = args?['command'];
    if (cmd is String && cmd.trim().isNotEmpty) return '命令: ${cmd.trim()}';
    if (cmd is List) {
      final joined = cmd.whereType<String>().join(' ').trim();
      if (joined.isNotEmpty) return '命令: $joined';
    }
    return '执行命令';
  }
  if (rawName == 'codex.fileChange') {
    final paths = _extractPathsFromArgs(args);
    if (paths.length == 1) return '文件变更: ${remoteWorkspaceBasename(paths.first)}';
    if (paths.isNotEmpty) return '文件变更 (${paths.length} 个文件)';
    return '文件变更';
  }
  if (rawName == 'codex.webSearch') {
    final q = _str(args?['query']);
    return (q != null && q.isNotEmpty) ? '搜索: $q' : '网页搜索';
  }
  if (rawName == 'codex.image') {
    final p = _str(args?['path']);
    return (p != null && p.isNotEmpty) ? '图片: ${remoteWorkspaceBasename(p)}' : '查看图片';
  }
  if (rawName == 'codex.subagent') return '子代理调用';
  return rawName;
}

List<String> _extractPathsFromArgs(Map<String, Object?>? args) {
  if (args == null) return const [];
  final out = <String>[];
  final seen = <String>{};

  void add(Object? value) {
    if (value is! String) return;
    final trimmed = value.trim();
    if (trimmed.isEmpty || trimmed.length > 260) return;
    if (seen.add(trimmed.toLowerCase())) out.add(trimmed);
  }

  for (final key in const [
    'path',
    'file',
    'filePath',
    'file_path',
    'AbsolutePath',
    'TargetFile',
    'targetFile',
    'savedPath',
  ]) {
    add(args[key]);
  }
  final changes = args['changes'];
  if (changes is List) {
    for (final c in changes) {
      if (c is Map) {
        add(c['path'] ?? c['file']);
      }
    }
  }
  final files = args['files'];
  if (files is List) {
    for (final f in files) {
      if (f is String) add(f);
      if (f is Map) add(f['path'] ?? f['file']);
    }
  }
  return out;
}

List<String> _mergePaths(List<String> a, List<String> b) {
  if (b.isEmpty) return a;
  if (a.isEmpty) return b;
  final seen = {for (final p in a) p.toLowerCase()};
  final merged = [...a];
  for (final p in b) {
    if (seen.add(p.toLowerCase())) merged.add(p);
  }
  return merged;
}

String _joinBlocks(String a, String b) {
  if (a.isEmpty) return b;
  if (b.isEmpty) return a;
  return '$a\n\n$b';
}

String? _str(Object? v) => v is String ? v : null;

int? _intVal(Object? v) => v is num ? v.toInt() : null;
