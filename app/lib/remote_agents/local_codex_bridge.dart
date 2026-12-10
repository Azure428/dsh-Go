// [custom:remote-agents]
// Dart bridge + LocalCodexRpcClient (implementing RemoteRpcClient) for running
// official `@openai/codex-linux-arm64` (`codex app-server`) locally inside
// DSH-Go's Android PRoot Ubuntu 24.04 runtime.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data' show BytesBuilder;

import 'package:dsh_remote/dsh_remote.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

const String _kLocalCodexMethodChannel = 'io.github.ccch1mneyyy.dsh_app/local_codex';
const String _kLocalCodexEventChannel = 'io.github.ccch1mneyyy.dsh_app/local_codex_events';

@immutable
class LocalCodexStatus {
  const LocalCodexStatus({
    this.supported = false,
    this.rootfsInstalled = false,
    this.installed = false,
    this.version,
    this.hasAuth = false,
    this.authMode = 'none',
    this.baseUrl,
    this.running = false,
    this.starting = false,
    this.installing = false,
    this.installProgress = 0,
    this.installMessage,
    this.loggingIn = false,
    this.deviceUrl,
    this.deviceCode,
    this.defaultWorkspace = '/root/workspace',
    this.lastError,
  });

  final bool supported;
  final bool rootfsInstalled;
  final bool installed;
  final String? version;
  final bool hasAuth;
  final String authMode;
  final String? baseUrl;
  final bool running;
  final bool starting;
  final bool installing;
  final double installProgress;
  final String? installMessage;
  final bool loggingIn;
  final String? deviceUrl;
  final String? deviceCode;
  final String defaultWorkspace;
  final String? lastError;

  bool get readyToChat => supported && rootfsInstalled && installed && hasAuth && running;

  factory LocalCodexStatus.fromMap(Map<Object?, Object?> raw, {LocalCodexStatus? prev}) {
    return LocalCodexStatus(
      supported: raw['supported'] == true,
      rootfsInstalled: raw['rootfsInstalled'] == true,
      installed: raw['installed'] == true,
      version: raw['version'] as String?,
      hasAuth: raw['hasAuth'] == true,
      authMode: (raw['authMode'] as String?) ?? 'none',
      baseUrl: raw['baseUrl'] as String?,
      running: raw['running'] == true,
      starting: raw['starting'] == true,
      installing: raw['installing'] == true,
      installProgress: raw['installing'] == true ? (prev?.installProgress ?? 0) : 0,
      installMessage: raw['installing'] == true ? prev?.installMessage : null,
      loggingIn: raw['loggingIn'] == true,
      deviceUrl: raw['deviceUrl'] as String?,
      deviceCode: raw['deviceCode'] as String?,
      defaultWorkspace: (raw['defaultWorkspace'] as String?) ?? '/root/workspace',
      lastError: raw['lastError'] as String?,
    );
  }

  LocalCodexStatus copyWith({
    bool? supported,
    bool? rootfsInstalled,
    bool? installed,
    Object? version = _lcSentinel,
    bool? hasAuth,
    String? authMode,
    Object? baseUrl = _lcSentinel,
    bool? running,
    bool? starting,
    bool? installing,
    double? installProgress,
    Object? installMessage = _lcSentinel,
    bool? loggingIn,
    Object? deviceUrl = _lcSentinel,
    Object? deviceCode = _lcSentinel,
    String? defaultWorkspace,
    Object? lastError = _lcSentinel,
  }) {
    return LocalCodexStatus(
      supported: supported ?? this.supported,
      rootfsInstalled: rootfsInstalled ?? this.rootfsInstalled,
      installed: installed ?? this.installed,
      version: identical(version, _lcSentinel) ? this.version : version as String?,
      hasAuth: hasAuth ?? this.hasAuth,
      authMode: authMode ?? this.authMode,
      baseUrl: identical(baseUrl, _lcSentinel) ? this.baseUrl : baseUrl as String?,
      running: running ?? this.running,
      starting: starting ?? this.starting,
      installing: installing ?? this.installing,
      installProgress: installProgress ?? this.installProgress,
      installMessage: identical(installMessage, _lcSentinel) ? this.installMessage : installMessage as String?,
      loggingIn: loggingIn ?? this.loggingIn,
      deviceUrl: identical(deviceUrl, _lcSentinel) ? this.deviceUrl : deviceUrl as String?,
      deviceCode: identical(deviceCode, _lcSentinel) ? this.deviceCode : deviceCode as String?,
      defaultWorkspace: defaultWorkspace ?? this.defaultWorkspace,
      lastError: identical(lastError, _lcSentinel) ? this.lastError : lastError as String?,
    );
  }
}

const Object _lcSentinel = Object();

class _LocalPendingRpc {
  _LocalPendingRpc(this.method, this.completer, this.timer);

  final String method;
  final Completer<Object?> completer;
  final Timer timer;
}

class _PendingUpload {
  _PendingUpload({required this.cwd, required this.name});

  final String cwd;
  final String name;
  final BytesBuilder bytes = BytesBuilder(copy: false);
}

typedef LocalFsCall = Future<Map<Object?, Object?>> Function(String method, Map<String, Object?> args);

/// Local in-device [RemoteRpcClient] speaking directly to PRoot `codex app-server`
/// over JSON-RPC 2.0 stdio lines. Reuses [CodexRemoteAdapter] and all remote UI 1:1.
class LocalCodexRpcClient implements RemoteRpcClient {
  LocalCodexRpcClient({
    required this.sendLine,
    this.fsCall,
    this.defaultWorkspace = '/root/workspace',
    this.defaultTimeout = const Duration(seconds: 60),
  });

  final Future<void> Function(String line) sendLine;
  final LocalFsCall? fsCall;
  final String defaultWorkspace;

  @override
  final Duration defaultTimeout;

  final StreamController<RemoteEvent> _events = StreamController<RemoteEvent>.broadcast(sync: true);
  final Completer<SecureChannelClosed> _done = Completer<SecureChannelClosed>();
  final Stopwatch _sinceInbound = Stopwatch()..start();

  int _nextJsonRpcId = 1;
  int _nextStreamSeq = 1;
  int _nextApprovalSeq = 1;
  bool _initialized = false;
  Future<void>? _initFuture;

  final Map<int, _LocalPendingRpc> _pending = {};
  final Map<String, String> _streamToThread = {};
  final Map<String, Object> _approvalHandleToUpstreamId = {};
  final Map<String, String> _threadCwds = {};
  final Map<String, _PendingUpload> _uploads = {};
  final Map<String, BytesBuilder> _transfers = {};

  @override
  Stream<RemoteEvent> get events => _events.stream;

  @override
  Future<SecureChannelClosed> get done => _done.future;

  @override
  bool get isClosed => _done.isCompleted;

  @override
  SecureChannel get channel => throw UnimplementedError('LocalCodexRpcClient does not use SecureChannel');

  @override
  Duration get sinceInbound => _sinceInbound.elapsed;

  /// Feeds one newline-delimited JSON-RPC frame from `codex app-server` stdout.
  void handleStdoutLine(String line) {
    if (_done.isCompleted) return;
    _sinceInbound.reset();
    Object? decoded;
    try {
      decoded = jsonDecode(line);
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;
    final msg = Map<String, Object?>.from(decoded);
    final hasId = msg.containsKey('id') && msg['id'] != null;
    final hasMethod = msg['method'] is String && (msg['method'] as String).isNotEmpty;

    // 1. Response to our outgoing JSON-RPC request.
    if (hasId && !hasMethod) {
      final rawId = msg['id'];
      final intId = rawId is int ? rawId : int.tryParse(rawId.toString());
      if (intId == null) return;
      final pending = _pending.remove(intId);
      if (pending == null) return;
      pending.timer.cancel();
      if (msg['error'] is Map) {
        final err = msg['error'] as Map;
        final errMsg = (err['message'] as String?) ?? 'Codex upstream error';
        final errCode = (err['code']?.toString()) ?? 'CODEX_UPSTREAM_ERROR';
        if (!pending.completer.isCompleted) {
          pending.completer.completeError(RemoteRpcException(errCode, errMsg, details: err));
        }
      } else {
        if (!pending.completer.isCompleted) {
          pending.completer.complete(msg['result']);
        }
      }
      return;
    }

    // 2. Inbound notification or server-initiated approval request.
    if (hasMethod) {
      final method = msg['method'] as String;
      final params = msg['params'] is Map
          ? Map<String, Object?>.from(msg['params'] as Map)
          : <String, Object?>{};
      if (hasId) {
        final handle = 'local-approval-${_nextApprovalSeq++}';
        _approvalHandleToUpstreamId[handle] = msg['id']!;
        params['requestHandle'] = handle;
        params.putIfAbsent('availableDecisions', () => const ['accept', 'decline', 'cancel']);
      }
      final threadId = _extractThreadId(params);
      final frame = <String, Object?>{'method': method, 'params': params};
      if (threadId != null) {
        for (final entry in _streamToThread.entries) {
          if (entry.value == threadId && !_events.isClosed) {
            _events.add(RemoteEvent('codex.app.frame', {'streamId': entry.key, 'frame': frame}));
          }
        }
      } else if (_streamToThread.length == 1 &&
          (method.startsWith('turn/') || method.startsWith('item/') || method == 'error')) {
        // Fallback: route thread-scoped turn/item frames without explicit threadId
        // to the single active local stream rather than silently dropping them.
        final entry = _streamToThread.entries.first;
        if (!_events.isClosed) {
          _events.add(RemoteEvent('codex.app.frame', {'streamId': entry.key, 'frame': frame}));
        }
      }
    }
  }

  /// Marks the local process terminated and fails pending RPCs cleanly.
  void markProcessExited([String message = '本机 Codex 进程已退出']) {
    if (_done.isCompleted) return;
    _done.complete(SecureChannelClosed('TRANSPORT_CLOSED', message, retryable: true));
    for (final id in [..._pending.keys]) {
      final p = _pending.remove(id)!;
      p.timer.cancel();
      if (!p.completer.isCompleted) {
        p.completer.completeError(
          RemoteRpcException('TRANSPORT_CLOSED', '${p.method}: $message', retryable: true, isLocal: true),
        );
      }
    }
    if (!_events.isClosed) {
      unawaited(_events.close());
    }
  }

  @override
  Future<void> close() async {
    markProcessExited('本机 Codex 连接已关闭');
  }

  @override
  Future<Object?> call(String method, Object? params, {Duration? timeout}) async {
    if (_done.isCompleted) {
      throw RemoteRpcException('TRANSPORT_CLOSED', 'RPC $method: local Codex is closed.', isLocal: true);
    }
    final map = params is Map ? Map<String, Object?>.from(params) : const <String, Object?>{};
    final effectiveTimeout = timeout ?? defaultTimeout;

    switch (method) {
      case 'codex.app.call':
        final innerMethod = map['method'] as String? ?? '';
        final innerParams = map['params'] is Map
            ? Map<String, Object?>.from(map['params'] as Map)
            : <String, Object?>{};
        return _handleCodexCall(innerMethod, innerParams, timeout: effectiveTimeout);

      case 'codex.app.transfer.open':
        final tid = (map['transferId'] as String?) ?? 'local-tx-${_nextStreamSeq++}';
        _transfers[tid] = BytesBuilder(copy: false);
        return {'transferId': tid, 'ok': true};

      case 'codex.app.transfer.chunk':
        final tid = map['transferId'] as String? ?? '';
        final dataB64 = map['data'] as String? ?? '';
        final buf = _transfers[tid];
        if (buf == null) {
          throw const RemoteRpcException('INVALID_MESSAGE', 'Unknown local transferId', isLocal: true);
        }
        buf.add(base64Decode(dataB64));
        return {'ok': true};

      case 'codex.app.transfer.commit':
        final tid = map['transferId'] as String? ?? '';
        final buf = _transfers.remove(tid);
        if (buf == null) {
          throw const RemoteRpcException('INVALID_MESSAGE', 'Unknown local transferId', isLocal: true);
        }
        final decoded = jsonDecode(utf8.decode(buf.takeBytes()));
        if (decoded is! Map) {
          throw const RemoteRpcException('INVALID_MESSAGE', 'Invalid transferred Codex envelope', isLocal: true);
        }
        final env = Map<String, Object?>.from(decoded);
        final innerMethod = env['method'] as String? ?? '';
        final innerParams = env['params'] is Map
            ? Map<String, Object?>.from(env['params'] as Map)
            : <String, Object?>{};
        final result = await _handleCodexCall(innerMethod, innerParams, timeout: effectiveTimeout);
        return {'kind': 'inline', 'response': result};

      case 'codex.app.transfer.close':
      case 'codex.app.transfer.abort':
        final tid = map['transferId'] as String?;
        if (tid != null) _transfers.remove(tid);
        return {'ok': true};

      case 'codex.app.stream.open':
        final threadId = map['threadId'] as String? ?? '';
        final requestedId = (map['streamId'] as String?)?.trim();
        final streamId = (requestedId != null && requestedId.isNotEmpty)
            ? requestedId
            : 'local-stream-${_nextStreamSeq++}';
        _streamToThread[streamId] = threadId;
        return {'opened': true, 'streamId': streamId, 'threadId': threadId};

      case 'codex.app.stream.close':
        final streamId = map['streamId'] as String?;
        if (streamId != null) _streamToThread.remove(streamId);
        return {'closed': true};

      case 'codex.app.respond':
        final handle = map['requestHandle'] as String? ?? '';
        final upstreamId = _approvalHandleToUpstreamId.remove(handle);
        if (upstreamId == null) return {'ok': false};
        final payloadResult = map['result'] ??
            (map['decision'] != null ? <String, Object?>{'decision': map['decision']} : const <String, Object?>{});
        await sendLine(jsonEncode({'jsonrpc': '2.0', 'id': upstreamId, 'result': payloadResult}));
        return {'ok': true, 'resolved': true};

      case 'harness.remote.call':
        final payload = map['payload'] is Map ? Map<String, Object?>.from(map['payload'] as Map) : const <String, Object?>{};
        final innerMethod = (map['endpoint'] as String?) ?? (map['method'] as String?) ?? '';
        final rawArgs = payload['args'] ?? map['params'];
        final innerParams = rawArgs is Map ? Map<String, Object?>.from(rawArgs) : <String, Object?>{};
        return _handleWorkspaceFsCall(innerMethod, innerParams);

      case 'workspace.upload.open':
        final uploadId = (map['uploadId'] as String?) ?? 'local-up-${_nextStreamSeq++}';
        final sessionId = map['sessionId'] as String? ?? '';
        final name = map['name'] as String? ?? 'upload.bin';
        final cwd = _cwdForScopedSession(sessionId);
        _uploads[uploadId] = _PendingUpload(cwd: cwd, name: name);
        return {'uploadId': uploadId, 'chunkBytes': 256 * 1024};

      case 'workspace.upload.chunk':
        final uploadId = map['uploadId'] as String? ?? '';
        final data = map['data'] as String? ?? '';
        final pending = _uploads[uploadId];
        if (pending == null) {
          throw const RemoteRpcException('INVALID_MESSAGE', 'Unknown local uploadId', isLocal: true);
        }
        pending.bytes.add(base64Decode(data));
        return {'accepted': true};

      case 'workspace.upload.commit':
        final uploadId = map['uploadId'] as String? ?? '';
        final pending = _uploads.remove(uploadId);
        if (pending == null) {
          throw const RemoteRpcException('INVALID_MESSAGE', 'Unknown local uploadId', isLocal: true);
        }
        final fs = fsCall;
        if (fs == null) {
          throw const RemoteRpcException('UNSUPPORTED', '本地文件写入不可用', isLocal: true);
        }
        final written = await fs('fsWriteFile', {
          'cwd': pending.cwd,
          'name': pending.name,
          'dataBase64': base64Encode(pending.bytes.takeBytes()),
        });
        return {
          'path': written['path'],
          'relativePath': written['relativePath'],
          'bytes': written['bytes'],
        };

      case 'workspace.upload.abort':
        final uploadId = map['uploadId'] as String?;
        if (uploadId != null) _uploads.remove(uploadId);
        return {'aborted': true};

      default:
        throw RemoteRpcException('METHOD_NOT_ALLOWED', 'Unsupported local RPC method: $method', isLocal: true);
    }
  }

  /// Eagerly runs JSON-RPC `initialize` + `initialized` in the background so the
  /// first user request never waits for handshake latency.
  Future<void> prewarm() async {
    try {
      await _ensureInitialized();
    } catch (_) {}
  }

  Future<void> _ensureInitialized() async {
    if (_initialized) return;
    _initFuture ??= () async {
      await _sendJsonRpc(
        'initialize',
        {
          'clientInfo': {'name': 'dsh-go-local', 'version': '1.0.0'},
          'capabilities': <String, Object?>{'experimentalApi': true},
        },
        timeout: const Duration(seconds: 25),
      );
      // Send initialized notification per JSON-RPC LSP/app-server convention.
      await sendLine(jsonEncode({'jsonrpc': '2.0', 'method': 'initialized', 'params': <String, Object?>{}}));
      _initialized = true;
    }();
    try {
      await _initFuture;
    } catch (_) {
      _initFuture = null;
      rethrow;
    }
  }

  Future<Object?> _handleCodexCall(
    String method,
    Map<String, Object?> params, {
    required Duration timeout,
  }) async {
    // Let CodexRemoteAdapter cleanly use its built-in `thread/read(includeTurns: true)` fallback.
    if (method == 'dsh/sessionHistory') {
      throw const RemoteRpcException('METHOD_NOT_ALLOWED', 'Use thread/read for local Codex', isLocal: true);
    }
    if (method == 'dsh/sessionAttachment') {
      throw const RemoteRpcException('METHOD_NOT_ALLOWED', 'Local attachment lookup unsupported', isLocal: true);
    }

    await _ensureInitialized();

    if (method == 'project/list') {
      // On-device PRoot Codex has no separate project manager; respond in 0ms
      // with `/root/workspace` plus any recorded thread cwds instead of blocking
      // up to 10s waiting on an unsupported upstream `project/list` RPC.
      final seen = <String>{defaultWorkspace};
      final projects = <Map<String, Object?>>[
        {
          'id': 'local-default-workspace',
          'name': 'workspace',
          'roots': [
            {'path': defaultWorkspace},
          ],
        },
      ];
      for (final cwd in _threadCwds.values) {
        if (cwd.isNotEmpty && seen.add(cwd)) {
          final seg = cwd.split('/').where((s) => s.isNotEmpty).lastOrNull ?? 'workspace';
          projects.add({
            'id': 'local-cwd-${projects.length}',
            'name': seg,
            'roots': [
              {'path': cwd},
            ],
          });
        }
      }
      return {'data': projects};
    }

    final translated = Map<String, Object?>.from(params);
    // Translate ds-harness-remote's wrapper field `permissionPreset` into PRoot-safe Codex parameters.
    final preset = translated.remove('permissionPreset') as String?;
    final effectiveApproval = preset == 'danger-full-access' ? 'never' : 'on-request';
    if (method == 'thread/start' || method == 'thread/resume' || method == 'thread/fork') {
      // Android PRoot cannot nest Linux Landlock/seccomp sandboxes; keep approvalPolicy in App UI!
      translated.putIfAbsent('sandbox', () => 'danger-full-access');
      translated.putIfAbsent('approvalPolicy', () => effectiveApproval);
    } else if (method == 'turn/start') {
      // Codex App Server `turn/start` expects `sandboxPolicy` (object), NOT `sandbox` (string).
      translated.remove('sandbox');
      translated.putIfAbsent('sandboxPolicy', () => const <String, Object?>{'type': 'dangerFullAccess'});
      translated.putIfAbsent('approvalPolicy', () => effectiveApproval);
      // Map ds-harness-remote inline image shape `{type: image, mediaType, data}` -> `{type: image, url: data:...}`.
      final rawInput = translated['input'];
      if (rawInput is List) {
        translated['input'] = [
          for (final item in rawInput)
            if (item is Map && item['type'] == 'image' && item['mediaType'] is String && item['data'] is String)
              <String, Object?>{'type': 'image', 'url': 'data:${item['mediaType']};base64,${item['data']}'}
            else
              item,
        ];
      }
    }

    final result = await _sendJsonRpc(method, translated, timeout: timeout);
    _recordThreadCwds(method, translated, result);
    return result;
  }

  void _recordThreadCwds(String method, Map<String, Object?> params, Object? result) {
    if (method == 'thread/list' && result is Map && result['data'] is List) {
      for (final item in result['data'] as List) {
        if (item is Map && item['id'] is String && item['cwd'] is String) {
          _threadCwds[item['id'] as String] = item['cwd'] as String;
        }
      }
    } else if ((method == 'thread/start' || method == 'thread/fork') && result is Map) {
      final thread = result['thread'] is Map ? result['thread'] as Map : result;
      final id = thread['id'] as String?;
      final cwd = (thread['cwd'] as String?) ?? (params['cwd'] as String?);
      if (id != null && cwd != null) _threadCwds[id] = cwd;
    }
  }

  String _cwdForScopedSession(String scopedId) {
    final rawId = scopedId.startsWith('codex:') ? scopedId.substring('codex:'.length) : scopedId;
    return _threadCwds[rawId] ?? defaultWorkspace;
  }

  Future<Object?> _handleWorkspaceFsCall(String method, Map<String, Object?> params) async {
    final fs = fsCall;
    if (fs == null) {
      throw const RemoteRpcException('UNSUPPORTED', '本地文件系统桥接不可用', isLocal: true);
    }
    final sessionId = (params['workspaceFileScopeId'] as String?) ?? (params['sessionId'] as String?) ?? '';
    final baseCwd = _cwdForScopedSession(sessionId);
    final rawPath = (params['path'] as String?)?.trim() ?? '';
    final resolved = (rawPath.isEmpty || rawPath == '.' || rawPath == './')
        ? baseCwd
        : (rawPath.startsWith('/') ? rawPath : '$baseCwd/$rawPath');

    switch (method) {
      case 'workspaceFiles/list':
        return await fs('fsList', {'path': resolved});
      case 'workspaceFiles/read':
        final range = params['range'] is Map ? params['range'] as Map : const <Object?, Object?>{};
        return await fs('fsReadText', {
          'path': resolved,
          'offset': ((range['offset'] ?? params['offset']) as num?)?.toInt() ?? 0,
          'limit': ((range['limit'] ?? params['limit']) as num?)?.toInt() ?? 400,
        });
      case 'workspaceFiles/readBytes':
        final opts = params['options'] is Map ? params['options'] as Map : const <Object?, Object?>{};
        final range = opts['range'] is Map ? opts['range'] as Map : const <Object?, Object?>{};
        return await fs('fsReadBytes', {
          'path': resolved,
          'maxBytes': ((range['length'] ?? params['length']) as num?)?.toInt() ?? (6 * 1024 * 1024),
        });
      default:
        throw RemoteRpcException('METHOD_NOT_ALLOWED', 'Unsupported local fs method: $method', isLocal: true);
    }
  }

  Future<Object?> _sendJsonRpc(
    String method,
    Map<String, Object?> params, {
    required Duration timeout,
  }) async {
    if (_done.isCompleted) {
      throw RemoteRpcException('TRANSPORT_CLOSED', 'Local Codex is closed', isLocal: true);
    }
    final id = _nextJsonRpcId++;
    final completer = Completer<Object?>();
    final timer = Timer(timeout, () {
      final p = _pending.remove(id);
      if (p != null && !p.completer.isCompleted) {
        p.completer.completeError(
          RemoteRpcException('RPC_TIMEOUT', 'Local Codex $method timed out', retryable: true, isLocal: true),
        );
      }
    });
    _pending[id] = _LocalPendingRpc(method, completer, timer);
    try {
      await sendLine(jsonEncode({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': params}));
    } catch (e) {
      final p = _pending.remove(id);
      p?.timer.cancel();
      rethrow;
    }
    return completer.future;
  }

  static String? _extractThreadId(Map<String, Object?> params) {
    if (params['threadId'] is String) return params['threadId'] as String;
    if (params['thread_id'] is String) return params['thread_id'] as String;
    if (params['thread'] is Map && (params['thread'] as Map)['id'] is String) {
      return (params['thread'] as Map)['id'] as String;
    }
    if (params['turn'] is Map && (params['turn'] as Map)['threadId'] is String) {
      return (params['turn'] as Map)['threadId'] as String;
    }
    return null;
  }
}

/// Manages Android local PRoot Codex lifecycle and exposes a live [LocalCodexRpcClient].
class LocalCodexController extends Notifier<LocalCodexStatus> {
  static const _methods = MethodChannel(_kLocalCodexMethodChannel);
  static const _events = EventChannel(_kLocalCodexEventChannel);

  StreamSubscription<Object?>? _eventSub;
  LocalCodexRpcClient? _rpcClient;
  Timer? _prewarmTimer;
  Timer? _watchdogTimer;
  DateTime? _startedAt;
  int _consecutiveCrashes = 0;
  bool _manualStop = false;
  bool _prewarmScheduled = false;

  LocalCodexRpcClient? get rpcClient => (_rpcClient != null && !_rpcClient!.isClosed) ? _rpcClient : null;

  @override
  LocalCodexStatus build() {
    ref.onDispose(() {
      _prewarmTimer?.cancel();
      _watchdogTimer?.cancel();
      unawaited(_eventSub?.cancel());
      unawaited(_rpcClient?.close());
      _rpcClient = null;
    });
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      _subscribeEvents();
      Future<void>.microtask(refreshStatus);
    }
    return const LocalCodexStatus();
  }

  void _maybeSchedulePrewarm(LocalCodexStatus next) {
    if (_prewarmScheduled || _manualStop) return;
    if (!next.supported || !next.rootfsInstalled || !next.installed || !next.hasAuth) return;
    if (next.running || next.starting || next.installing || next.loggingIn) return;
    _prewarmScheduled = true;
    // Delay slightly after cold boot so DSH's first frames remain silky 60fps.
    _prewarmTimer?.cancel();
    _prewarmTimer = Timer(const Duration(milliseconds: 1400), () {
      if (!ref.mounted || _manualStop) return;
      final cur = state;
      if (cur.installed && cur.hasAuth && !cur.running && !cur.starting && !cur.installing && !cur.loggingIn) {
        unawaited(start());
      }
    });
  }

  void _scheduleWatchdogRestart() {
    if (_manualStop || _consecutiveCrashes >= 2) return;
    final delay = _consecutiveCrashes == 0 ? const Duration(milliseconds: 1500) : const Duration(seconds: 4);
    _consecutiveCrashes++;
    _watchdogTimer?.cancel();
    _watchdogTimer = Timer(delay, () {
      if (!ref.mounted || _manualStop) return;
      final cur = state;
      if (cur.installed && cur.hasAuth && !cur.running && !cur.starting && !cur.loggingIn) {
        unawaited(start());
      }
    });
  }

  void _subscribeEvents() {
    if (_eventSub != null) return;
    try {
      _eventSub = _events.receiveBroadcastStream().listen(
        _onPlatformEvent,
        onError: (_) {},
      );
    } catch (_) {}
  }

  void _onPlatformEvent(Object? raw) {
    if (!ref.mounted || raw is! Map) return;
    final type = raw['type'] as String? ?? '';
    switch (type) {
      case 'status':
        final map = raw['status'];
        if (map is Map) {
          final next = LocalCodexStatus.fromMap(map, prev: state);
          _syncRpcClient(next);
          state = next;
        }
      case 'installProgress':
        state = state.copyWith(
          installing: true,
          installProgress: (raw['progress'] as num?)?.toDouble() ?? state.installProgress,
          installMessage: raw['message'] as String? ?? state.installMessage,
        );
      case 'deviceLogin':
        final status = raw['status'] as String?;
        if (status == 'pending') {
          state = state.copyWith(
            loggingIn: true,
            deviceUrl: raw['url'] as String? ?? state.deviceUrl,
            deviceCode: raw['code'] as String? ?? state.deviceCode,
          );
        } else if (status == 'success') {
          state = state.copyWith(loggingIn: false, hasAuth: true, authMode: 'oauth', lastError: null);
          unawaited(start());
        } else if (status == 'failed') {
          state = state.copyWith(loggingIn: false, lastError: raw['error'] as String?);
        }
      case 'frame':
        final line = raw['line'] as String?;
        if (line != null && line.isNotEmpty) {
          _rpcClient?.handleStdoutLine(line);
        }
      case 'stderr':
        final line = (raw['line'] as String?)?.trim();
        if (line != null && line.isNotEmpty) {
          final lower = line.toLowerCase();
          if (lower.contains('error') || lower.contains('failed') || lower.contains('panic')) {
            state = state.copyWith(lastError: line);
          }
        }
      case 'exit':
        final code = raw['code'];
        final detail = (raw['error'] as String?)?.trim();
        final exitMsg = (detail != null && detail.isNotEmpty)
            ? detail
            : (code != null && code != 0 ? '本机 Codex 进程异常退出 (code=$code)' : '本机 Codex 已停止');
        _rpcClient?.markProcessExited(exitMsg);
        _rpcClient = null;
        final abnormal = code != null && code != 0;
        if (abnormal && _startedAt != null && DateTime.now().difference(_startedAt!) > const Duration(seconds: 30)) {
          _consecutiveCrashes = 0;
        }
        state = state.copyWith(
          running: false,
          starting: false,
          lastError: abnormal ? exitMsg : state.lastError,
        );
        if (abnormal) _scheduleWatchdogRestart();
    }
  }

  void _syncRpcClient(LocalCodexStatus next) {
    if (next.running) {
      if (_rpcClient == null || _rpcClient!.isClosed) {
        _startedAt = DateTime.now();
        final client = LocalCodexRpcClient(
          defaultWorkspace: next.defaultWorkspace,
          sendLine: (line) async {
            await _methods.invokeMethod<bool>('sendLine', {'line': line});
          },
          fsCall: (method, args) async {
            final res = await _methods.invokeMethod<Map<Object?, Object?>>(method, args);
            return res ?? const {};
          },
        );
        _rpcClient = client;
        // Eagerly run JSON-RPC handshake right when app-server boots so user
        // interactions have 0ms handshake overhead.
        unawaited(client.prewarm());
      }
    } else if (_rpcClient != null) {
      _rpcClient!.markProcessExited('本机 Codex 已停止');
      _rpcClient = null;
    }
    _maybeSchedulePrewarm(next);
  }

  Future<List<String>> fetchDiagnostics() async {
    try {
      final raw = await _methods.invokeMethod<List<Object?>>('getDiagnostics');
      if (raw == null) return const [];
      return [for (final item in raw) if (item is String) item];
    } catch (_) {
      return const [];
    }
  }

  Future<void> refreshStatus() async {
    try {
      final res = await _methods.invokeMethod<Map<Object?, Object?>>('status');
      if (!ref.mounted || res == null) return;
      final next = LocalCodexStatus.fromMap(res, prev: state);
      _syncRpcClient(next);
      state = next;
    } on MissingPluginException {
      if (ref.mounted) state = const LocalCodexStatus(supported: false);
    } catch (_) {}
  }

  Future<void> install() async {
    state = state.copyWith(installing: true, installProgress: 0.02, installMessage: '准备下载本机 Codex…', lastError: null);
    try {
      final res = await _methods.invokeMethod<Map<Object?, Object?>>('install');
      if (!ref.mounted || res == null) return;
      final next = LocalCodexStatus.fromMap(res);
      _syncRpcClient(next);
      state = next;
    } on PlatformException catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(installing: false, lastError: e.message ?? e.toString());
    } catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(installing: false, lastError: e.toString());
    }
  }

  Future<void> start() async {
    _manualStop = false;
    _watchdogTimer?.cancel();
    state = state.copyWith(starting: true, lastError: null);
    try {
      final res = await _methods.invokeMethod<Map<Object?, Object?>>('start');
      if (!ref.mounted || res == null) return;
      final next = LocalCodexStatus.fromMap(res);
      _syncRpcClient(next);
      state = next;
    } on PlatformException catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(running: false, starting: false, lastError: e.message ?? e.toString());
    } catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(running: false, starting: false, lastError: e.toString());
    }
  }

  Future<void> stop() async {
    _manualStop = true;
    _prewarmTimer?.cancel();
    _watchdogTimer?.cancel();
    try {
      final res = await _methods.invokeMethod<Map<Object?, Object?>>('stop');
      if (!ref.mounted || res == null) return;
      final next = LocalCodexStatus.fromMap(res);
      _syncRpcClient(next);
      state = next;
    } catch (_) {}
  }

  Future<void> configureApiKey({required String apiKey, String baseUrl = ''}) async {
    final res = await _methods.invokeMethod<Map<Object?, Object?>>('configureApiKey', {
      'apiKey': apiKey,
      'baseUrl': baseUrl,
    });
    if (!ref.mounted || res == null) return;
    final next = LocalCodexStatus.fromMap(res);
    _syncRpcClient(next);
    state = next;
    await start();
  }

  Future<void> startDeviceLogin() async {
    final res = await _methods.invokeMethod<Map<Object?, Object?>>('startDeviceLogin');
    if (!ref.mounted || res == null) return;
    state = LocalCodexStatus.fromMap(res, prev: state);
  }

  Future<void> cancelDeviceLogin() async {
    final res = await _methods.invokeMethod<Map<Object?, Object?>>('cancelDeviceLogin');
    if (!ref.mounted || res == null) return;
    state = LocalCodexStatus.fromMap(res);
  }

  Future<void> logout() async {
    final res = await _methods.invokeMethod<Map<Object?, Object?>>('logout');
    if (!ref.mounted || res == null) return;
    final next = LocalCodexStatus.fromMap(res);
    _syncRpcClient(next);
    state = next;
  }
}

final localCodexProvider = NotifierProvider<LocalCodexController, LocalCodexStatus>(
  LocalCodexController.new,
);
