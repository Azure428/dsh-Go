// [custom:remote-agents]
// Chunked file upload helper for ds-harness-remote's `workspace.upload.*` protocol
// (`WorkspaceUploadHost` supports `codex:<threadId>`, `acp:<sessionId>`, `<backend>:<sessionId>`).

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:dsh_remote/dsh_remote.dart';

import 'remote_agent_models.dart';
import 'remote_agent_uuid.dart';

const int _defaultUploadChunkBytes = 64 * 1024;
const int _maxRemoteWorkspaceUploadBytes = 20 * 1024 * 1024;

/// Uploads [bytes] into the workspace root of [scopedSessionId] using `workspace.upload.*`.
///
/// [scopedSessionId] must match `ds-harness-remote`'s session workspace scope:
/// - Codex: `codex:<threadId>`
/// - Antigravity Desktop (`antigravity`): `acp:<sessionId>`
/// - Other ACP backends (e.g. `agy-cli`): `<backend>:<sessionId>`
Future<RemoteUploadedFile> uploadRemoteWorkspaceFile(
  RemoteRpcClient rpc, {
  required String scopedSessionId,
  required String name,
  required Uint8List bytes,
  String Function()? uuidGenerator,
  void Function(int sent, int total)? onProgress,
  Duration timeout = const Duration(seconds: 60),
}) async {
  final cleanName = _sanitizeUploadFileName(name);
  if (bytes.length > _maxRemoteWorkspaceUploadBytes) {
    throw const RemoteRpcException(
      'UPLOAD_LIMIT',
      '单个文件超过远程上传上限 (20 MB)',
      isLocal: true,
    );
  }

  final uploadId = (uuidGenerator ?? generateRemoteUuidV4)();
  final scope = <String, Object?>{'sessionId': scopedSessionId, 'uploadId': uploadId};
  var opened = false;
  var committed = false;

  try {
    final openRes = await rpc.call(
      'workspace.upload.open',
      {
        ...scope,
        'name': cleanName,
        'totalBytes': bytes.length,
      },
      timeout: timeout,
    );
    opened = true;
    final hostChunk = openRes is Map && openRes['chunkBytes'] is num ? (openRes['chunkBytes'] as num).toInt() : null;
    final chunkSize = (hostChunk != null && hostChunk > 0 && hostChunk <= _defaultUploadChunkBytes)
        ? hostChunk
        : _defaultUploadChunkBytes;

    var offset = 0;
    onProgress?.call(0, bytes.length);
    while (offset < bytes.length) {
      final end = min(offset + chunkSize, bytes.length);
      final chunk = Uint8List.sublistView(bytes, offset, end);
      await rpc.call(
        'workspace.upload.chunk',
        {
          ...scope,
          'offset': offset,
          'data': base64Encode(chunk),
        },
        timeout: timeout,
      );
      offset = end;
      onProgress?.call(offset, bytes.length);
    }

    final commitRes = await rpc.call('workspace.upload.commit', scope, timeout: timeout);
    committed = true;
    if (commitRes is Map) {
      final finalName = commitRes['name'] is String && (commitRes['name'] as String).isNotEmpty
          ? commitRes['name'] as String
          : cleanName;
      final finalPath = commitRes['path'] is String && (commitRes['path'] as String).isNotEmpty
          ? commitRes['path'] as String
          : './$finalName';
      final finalBytes = commitRes['bytes'] is num ? (commitRes['bytes'] as num).toInt() : bytes.length;
      return RemoteUploadedFile(name: finalName, path: finalPath, bytes: finalBytes);
    }
    return RemoteUploadedFile(name: cleanName, path: './$cleanName', bytes: bytes.length);
  } catch (_) {
    if (opened && !committed && !rpc.isClosed) {
      unawaited(
        rpc
            .call('workspace.upload.abort', scope, timeout: const Duration(seconds: 5))
            .then((_) {}, onError: (Object _) {}),
      );
    }
    rethrow;
  }
}

String _sanitizeUploadFileName(String raw) {
  var name = raw.trim().replaceAll(RegExp(r'[/\\:*?"<>|\r\n\0]+'), '_');
  if (name.isEmpty || name == '.' || name == '..') {
    name = 'upload_${DateTime.now().millisecondsSinceEpoch}.bin';
  }
  return name;
}
