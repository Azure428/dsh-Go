// [custom:remote-agents]
// Unified models for remote Codex and Antigravity (ACP) agents exposed by
// ds-harness-remote over the existing RemoteTunnelCarrier channel.

import 'package:flutter/foundation.dart';

/// Which backend family is currently selected on a remote ds-harness-remote host.
enum RemoteAgentKind {
  dsh,
  codex,
  antigravity;

  String get label => switch (this) {
    RemoteAgentKind.dsh => 'DSH',
    RemoteAgentKind.codex => 'Codex',
    RemoteAgentKind.antigravity => 'Antigravity',
  };

  String get shortLabel => switch (this) {
    RemoteAgentKind.dsh => 'DSH',
    RemoteAgentKind.codex => 'Codex',
    RemoteAgentKind.antigravity => 'AGY',
  };
}

/// An Antigravity / AGY ACP backend advertised by the connected host
/// (e.g. `antigravity` for Desktop, `agy-cli` for CLI, `agy-acc2` for a second account).
@immutable
class AcpBackendOption {
  const AcpBackendOption({
    required this.id,
    required this.label,
    this.subtitle,
  });

  final String id;
  final String label;
  final String? subtitle;

  @override
  bool operator ==(Object other) =>
      other is AcpBackendOption && other.id == id && other.label == label && other.subtitle == subtitle;

  @override
  int get hashCode => Object.hash(id, label, subtitle);

  static AcpBackendOption fromBackendId(String id) {
    final lower = id.toLowerCase();
    if (lower == 'antigravity') {
      return const AcpBackendOption(id: 'antigravity', label: '桌面端', subtitle: 'Antigravity Desktop');
    }
    if (lower == 'agy-cli' || lower == 'agy') {
      return AcpBackendOption(id: id, label: 'AGY CLI', subtitle: '本地 agy 命令行');
    }
    if (lower.startsWith('antigravity-')) {
      final suffix = id.substring('antigravity-'.length);
      return AcpBackendOption(id: id, label: '桌面·$suffix', subtitle: id);
    }
    if (lower.startsWith('agy-')) {
      final suffix = id.substring('agy-'.length);
      return AcpBackendOption(id: id, label: 'AGY·$suffix', subtitle: id);
    }
    return AcpBackendOption(id: id, label: id, subtitle: id);
  }
}

/// Capabilities advertised by the connected ds-harness-remote host.
@immutable
class RemoteAgentCapabilities {
  const RemoteAgentCapabilities({
    this.codex = false,
    this.antigravity = false,
    this.acpHistoryPage = false,
    this.agyBackends = const [],
  });

  final bool codex;
  final bool antigravity;
  final bool acpHistoryPage;
  final List<AcpBackendOption> agyBackends;

  bool get hasAnyExtraAgent => codex || antigravity;

  String get defaultAgyBackendId => agyBackends.isNotEmpty ? agyBackends.first.id : 'antigravity';

  bool supportsAgyBackend(String backendId) => agyBackends.any((b) => b.id == backendId);

  AcpBackendOption? agyBackendById(String backendId) {
    for (final b in agyBackends) {
      if (b.id == backendId) return b;
    }
    return null;
  }

  bool supports(RemoteAgentKind kind) => switch (kind) {
    RemoteAgentKind.dsh => true,
    RemoteAgentKind.codex => codex,
    RemoteAgentKind.antigravity => antigravity,
  };

  List<RemoteAgentKind> get availableKinds => [
    RemoteAgentKind.dsh,
    if (codex) RemoteAgentKind.codex,
    if (antigravity) RemoteAgentKind.antigravity,
  ];

  @override
  bool operator ==(Object other) =>
      other is RemoteAgentCapabilities &&
      other.codex == codex &&
      other.antigravity == antigravity &&
      other.acpHistoryPage == acpHistoryPage &&
      listEquals(other.agyBackends, agyBackends);

  @override
  int get hashCode => Object.hash(codex, antigravity, acpHistoryPage, Object.hashAll(agyBackends));

  static bool _isAgyBackendId(String id) {
    final lower = id.toLowerCase();
    return lower == 'antigravity' ||
        lower == 'agy' ||
        lower.startsWith('antigravity-') ||
        lower.startsWith('antigravity_') ||
        lower.startsWith('agy-') ||
        lower.startsWith('agy_');
  }

  /// Parses `capabilities` and `workspaceTypes` from `RemoteHostSession`.
  static RemoteAgentCapabilities fromHostSession({
    required List<String> capabilities,
    Object? workspaceTypes,
  }) {
    final capSet = capabilities.toSet();
    final typeMap = <String, bool>{};
    final labelMap = <String, String>{};
    if (workspaceTypes is List) {
      for (final raw in workspaceTypes) {
        if (raw is Map) {
          final id = raw['id'];
          final avail = raw['available'];
          if (id is String && avail is bool) {
            typeMap[id] = avail;
          }
          final label = raw['label'] ?? raw['name'];
          if (id is String && label is String && label.trim().isNotEmpty) {
            labelMap[id] = label.trim();
          }
        }
      }
    }

    bool isAvailable(String id, String capability) {
      if (!capSet.contains(capability)) return false;
      final explicit = typeMap[id];
      return explicit ?? true;
    }

    // Discover all Antigravity / AGY ACP backends advertised as `agent.acp.<id>.v1`.
    final agyIds = <String>{};
    final acpCapPattern = RegExp(r'^agent\.acp\.([a-zA-Z0-9][a-zA-Z0-9_-]{0,31})\.v1$');
    for (final cap in capabilities) {
      final m = acpCapPattern.firstMatch(cap);
      if (m == null) continue;
      final id = m.group(1)!;
      if (!_isAgyBackendId(id)) continue;
      if (typeMap[id] == false) continue;
      agyIds.add(id);
    }

    // Order: `antigravity` (Desktop) first, then `agy-cli`, then custom profiles alphabetically.
    final sortedIds = agyIds.toList()
      ..sort((a, b) {
        int rank(String id) {
          final l = id.toLowerCase();
          if (l == 'antigravity') return 0;
          if (l == 'agy-cli' || l == 'agy') return 1;
          return 2;
        }

        final r = rank(a).compareTo(rank(b));
        return r != 0 ? r : a.compareTo(b);
      });

    final agyBackends = <AcpBackendOption>[
      for (final id in sortedIds)
        () {
          final base = AcpBackendOption.fromBackendId(id);
          final hostLabel = labelMap[id];
          if (id != 'antigravity' && id != 'agy-cli' && hostLabel != null && hostLabel != id) {
            return AcpBackendOption(id: id, label: hostLabel, subtitle: base.subtitle);
          }
          return base;
        }(),
    ];

    return RemoteAgentCapabilities(
      codex: isAvailable('codex', 'codex.appserver.v1'),
      antigravity: agyBackends.isNotEmpty,
      acpHistoryPage: capSet.contains('agent.acp.history.page.v1'),
      agyBackends: agyBackends,
    );
  }
}

/// A remote project/workspace root on the connected computer.
@immutable
class RemoteAgentWorkspace {
  const RemoteAgentWorkspace({
    required this.path,
    required this.name,
    this.updatedAtMs = 0,
  });

  final String path;
  final String name;
  final int updatedAtMs;
}

/// A single conversation/thread belonging to Codex or Antigravity.
@immutable
class RemoteAgentConversation {
  const RemoteAgentConversation({
    required this.id,
    required this.kind,
    required this.title,
    this.backendId,
    this.cwd,
    this.preview,
    this.model,
    this.status = 'idle',
    this.updatedAtMs = 0,
    this.pinned = false,
    this.isBlank = false,
  });

  final String id;
  final RemoteAgentKind kind;
  final String title;

  /// ACP backend ID for Antigravity conversations (e.g. `antigravity`, `agy-cli`).
  final String? backendId;
  final String? cwd;
  final String? preview;
  final String? model;
  final String status;
  final int updatedAtMs;
  final bool pinned;

  /// True for a freshly created blank conversation not yet sent a prompt.
  final bool isBlank;

  bool get isRunning => status == 'running' || status == 'waiting';

  RemoteAgentConversation copyWith({
    String? title,
    String? backendId,
    String? cwd,
    String? preview,
    String? model,
    String? status,
    int? updatedAtMs,
    bool? pinned,
    bool? isBlank,
  }) {
    return RemoteAgentConversation(
      id: id,
      kind: kind,
      title: title ?? this.title,
      backendId: backendId ?? this.backendId,
      cwd: cwd ?? this.cwd,
      preview: preview ?? this.preview,
      model: model ?? this.model,
      status: status ?? this.status,
      updatedAtMs: updatedAtMs ?? this.updatedAtMs,
      pinned: pinned ?? this.pinned,
      isBlank: isBlank ?? this.isBlank,
    );
  }
}

/// A selectable reasoning-effort option for a remote model.
@immutable
class RemoteEffortOption {
  const RemoteEffortOption({
    required this.id,
    required this.label,
    this.description,
  });

  final String id;
  final String label;
  final String? description;
}

/// A selectable remote model advertised by Codex (`model/list`) or ACP (`dsh/sessionModels`).
@immutable
class RemoteModelOption {
  const RemoteModelOption({
    required this.id,
    required this.name,
    this.description,
    this.isDefault = false,
    this.efforts = const [],
    this.defaultEffort,
  });

  final String id;
  final String name;
  final String? description;
  final bool isDefault;
  final List<RemoteEffortOption> efforts;
  final String? defaultEffort;
}

/// Current active model and optional reasoning effort for the open conversation.
@immutable
class RemoteModelSelection {
  const RemoteModelSelection({
    required this.modelId,
    this.modelName,
    this.reasoningEffort,
  });

  final String modelId;
  final String? modelName;
  final String? reasoningEffort;

  String get displayName => (modelName != null && modelName!.isNotEmpty) ? modelName! : modelId;

  RemoteModelSelection copyWith({
    String? modelId,
    String? modelName,
    Object? reasoningEffort = _modelSentinel,
  }) {
    return RemoteModelSelection(
      modelId: modelId ?? this.modelId,
      modelName: modelName ?? this.modelName,
      reasoningEffort: identical(reasoningEffort, _modelSentinel)
          ? this.reasoningEffort
          : reasoningEffort as String?,
    );
  }
}

const Object _modelSentinel = Object();

/// An ACP operating mode (e.g. Plan / Agent / Fast) returned by `dsh/sessionModes`.
@immutable
class RemoteModeOption {
  const RemoteModeOption({
    required this.id,
    required this.name,
    this.description,
  });

  final String id;
  final String name;
  final String? description;
}

/// An image attached to a message or tool output.
@immutable
class RemoteChatImage {
  const RemoteChatImage({
    this.attachmentId,
    this.mimeType,
    this.base64Data,
    this.path,
    this.url,
  });

  final String? attachmentId;
  final String? mimeType;
  final String? base64Data;
  final String? path;
  final String? url;
}

/// One entry in a remote workspace directory listing (`workspaceFiles/list`).
@immutable
class RemoteFileEntry {
  const RemoteFileEntry({
    required this.name,
    required this.relativePath,
    required this.isDirectory,
    this.size,
  });

  final String name;
  final String relativePath;
  final bool isDirectory;
  final int? size;
}

/// Result of reading a remote workspace file (`workspaceFiles/read` or `readBytes`).
@immutable
class RemoteFileContent {
  const RemoteFileContent({
    required this.absolutePath,
    this.text,
    this.bytes,
    this.version = '',
    this.offset = 0,
    this.lines = 0,
    this.usesLinePagination = false,
    this.eof = true,
    this.totalBytes,
  });

  final String absolutePath;
  final String? text;
  final Uint8List? bytes;
  final String version;
  final int offset;
  final int lines;
  final bool usesLinePagination;
  final bool eof;
  final int? totalBytes;

  bool get isBinary => bytes != null;
}

enum RemoteMessageRole { user, assistant, system, error }

/// A collapsible tool execution or file-change entry inside an assistant turn.
@immutable
class RemoteToolStep {
  const RemoteToolStep({
    required this.id,
    required this.name,
    this.inputSummary,
    this.output,
    this.status = 'running',
    this.remoteDetailId,
    this.filePaths = const [],
  });

  final String id;
  final String name;
  final String? inputSummary;
  final String? output;
  final String status;

  /// When Codex `previewHistory: true` truncates a large tool output, this ID
  /// can be expanded on demand via `dsh/historyDetail`.
  final String? remoteDetailId;
  final List<String> filePaths;

  bool get isRunning => status == 'running' || status == 'inProgress' || status == 'pending';
  bool get isFailed => status == 'failed' || status == 'declined';

  RemoteToolStep copyWith({
    String? name,
    String? inputSummary,
    String? output,
    String? status,
    Object? remoteDetailId = _modelSentinel,
    List<String>? filePaths,
  }) {
    return RemoteToolStep(
      id: id,
      name: name ?? this.name,
      inputSummary: inputSummary ?? this.inputSummary,
      output: output ?? this.output,
      status: status ?? this.status,
      remoteDetailId: identical(remoteDetailId, _modelSentinel)
          ? this.remoteDetailId
          : remoteDetailId as String?,
      filePaths: filePaths ?? this.filePaths,
    );
  }
}

/// A single rendered chat entry (user message, assistant reply with optional
/// reasoning/tool steps, inline images, or error banner).
@immutable
class RemoteChatEntry {
  const RemoteChatEntry({
    required this.id,
    required this.role,
    this.seq,
    this.text = '',
    this.reasoning = '',
    this.tools = const [],
    this.images = const [],
    this.filePaths = const [],
    this.streaming = false,
  });

  final String id;
  final RemoteMessageRole role;
  final int? seq;
  final String text;
  final String reasoning;
  final List<RemoteToolStep> tools;
  final List<RemoteChatImage> images;
  final List<String> filePaths;
  final bool streaming;

  RemoteChatEntry copyWith({
    int? seq,
    String? text,
    String? reasoning,
    List<RemoteToolStep>? tools,
    List<RemoteChatImage>? images,
    List<String>? filePaths,
    bool? streaming,
  }) {
    return RemoteChatEntry(
      id: id,
      role: role,
      seq: seq ?? this.seq,
      text: text ?? this.text,
      reasoning: reasoning ?? this.reasoning,
      tools: tools ?? this.tools,
      images: images ?? this.images,
      filePaths: filePaths ?? this.filePaths,
      streaming: streaming ?? this.streaming,
    );
  }
}

/// An interactive tool/permission approval card waiting for the user's tap.
@immutable
class RemoteApprovalRequest {
  const RemoteApprovalRequest({
    required this.requestHandle,
    required this.kind,
    required this.toolName,
    this.detail,
    this.method,
  });

  final String requestHandle;
  final RemoteAgentKind kind;
  final String toolName;
  final String? detail;
  final String? method;
}

/// Extracts the last path component from a Windows or POSIX directory path.
String remoteWorkspaceBasename(String path) {
  final trimmed = path.replaceAll(RegExp(r'[/\\]+$'), '');
  if (trimmed.isEmpty) return path;
  final parts = trimmed.split(RegExp(r'[/\\]'));
  return parts.isEmpty ? trimmed : parts.last;
}

/// Human-friendly Chinese label for a reasoning effort level.
String formatRemoteEffortLabel(String effortId, [String? fallback]) => switch (effortId.toLowerCase()) {
  'off' || 'none' => '关闭',
  'minimal' => '极简',
  'low' => '低',
  'medium' => '中',
  'high' => '高',
  'xhigh' => '超高',
  'max' => '最大',
  'ultra' => '极致',
  _ => (fallback != null && fallback.isNotEmpty) ? fallback : effortId,
};

/// Human-friendly Chinese label for a permission preset.
String formatRemotePermissionLabel(String? preset) => switch (preset) {
  'danger-full-access' => '完全权限',
  'workspace-write' => '工作区读写',
  _ => '默认权限',
};

/// Formats byte sizes compactly (e.g. `1.4 KB`, `3.2 MB`).
String formatRemoteFileSize(int? bytes) {
  if (bytes == null || bytes < 0) return '';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
}

const Set<String> _imageExtensions = {'png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp', 'ico'};
const Set<String> _markdownExtensions = {'md', 'markdown', 'mdx'};

bool isRemoteImagePath(String path) {
  final dot = path.lastIndexOf('.');
  if (dot < 0 || dot == path.length - 1) return false;
  return _imageExtensions.contains(path.substring(dot + 1).toLowerCase());
}

bool isRemoteMarkdownPath(String path) {
  final dot = path.lastIndexOf('.');
  if (dot < 0 || dot == path.length - 1) return false;
  return _markdownExtensions.contains(path.substring(dot + 1).toLowerCase());
}

final RegExp _fileUriPattern = RegExp(r'file:///([A-Za-z]:/[^\s\)\]\>"\x27#]+|/[^\s\)\]\>"\x27#]+)');
final RegExp _winPathPattern = RegExp(r'(?<![A-Za-z0-9_])([A-Za-z]:\\[^\s\)\]\>"\x27`,;:]+\.[A-Za-z0-9]{1,8})');
final RegExp _inlineCodePathPattern = RegExp(
  r'`((?:[A-Za-z0-9_.\-/\\]+/[A-Za-z0-9_.\-]+\.[A-Za-z0-9]{1,8}|[A-Za-z]:[/\\][^\s`]+\.[A-Za-z0-9]{1,8})(?::\d+(?::\d+)?)?)`',
);

/// Result of uploading a file into a remote Codex/ACP session workspace (`workspace.upload.*`).
@immutable
class RemoteUploadedFile {
  const RemoteUploadedFile({
    required this.name,
    required this.path,
    required this.bytes,
  });

  final String name;
  final String path;
  final int bytes;
}

/// Normalizes a file path extracted from chat markdown, `file:///` URIs, or tool outputs.
String normalizeRemoteFilePath(String raw) {
  var p = raw.trim();
  if (p.isEmpty) return p;
  if (p.startsWith('file:///')) {
    p = p.substring('file:///'.length);
    try {
      p = Uri.decodeFull(p);
    } catch (_) {}
  } else if (p.startsWith('file://')) {
    p = p.substring('file://'.length);
    try {
      p = Uri.decodeFull(p);
    } catch (_) {}
  }
  // Strip anchor `#L10-L20` and line/column `:42:10` suffixes.
  p = p.replaceFirst(RegExp(r'#.*$'), '');
  p = p.replaceFirst(RegExp(r':\d+(?::\d+)?$'), '');
  // On Windows, `file:///C:/...` sometimes arrives as `/C:/...`.
  if (RegExp(r'^/[A-Za-z]:[/\\]').hasMatch(p)) {
    p = p.substring(1);
  }
  return p.trim();
}

/// True when [path] is an absolute Windows (`C:\...`, `C:/...`, `\\server\...`) or POSIX (`/...`) path.
bool isAbsoluteRemotePath(String path) {
  final p = normalizeRemoteFilePath(path);
  return RegExp(r'^[A-Za-z]:[/\\]').hasMatch(p) || p.startsWith(r'\\') || p.startsWith('/');
}

/// Joins a workspace root directory with a relative file path preserving Windows or POSIX separators.
String joinRemotePath(String baseDir, String relPath) {
  final sep = baseDir.contains(r'\') && !baseDir.contains('/') ? r'\' : '/';
  final cleanBase = baseDir.replaceAll(RegExp(r'[/\\]+$'), '');
  final cleanRel = relPath.replaceFirst(RegExp(r'^(\.[/\\])+'), '').replaceAll(RegExp(r'^[/\\]+'), '');
  if (cleanBase.isEmpty) return cleanRel;
  if (cleanRel.isEmpty) return cleanBase;
  final normalizedRel = sep == r'\' ? cleanRel.replaceAll('/', r'\') : cleanRel.replaceAll(r'\', '/');
  return '$cleanBase$sep$normalizedRel';
}

/// Maps a Codex or Antigravity tool step name to a native DSH [ToolGlyph] name.
String mapRemoteToolGlyphName(String rawName) {
  final lower = rawName.toLowerCase();
  if (lower.startsWith('命令') ||
      lower.contains('command') ||
      lower.contains('bash') ||
      lower.contains('shell') ||
      lower.contains('pwsh') ||
      lower.contains('terminal')) {
    return 'bash';
  }
  if (lower.startsWith('文件变更') ||
      lower.contains('edit') ||
      lower.contains('write') ||
      lower.contains('replace') ||
      lower.contains('patch') ||
      lower.contains('filechange')) {
    return 'edit';
  }
  if (lower.startsWith('查看图片') || lower.startsWith('图片') || lower.contains('image')) {
    return 'read_image';
  }
  if (lower.contains('read') || lower.contains('view_file') || lower.contains('cat')) {
    return 'read';
  }
  if (lower.startsWith('搜索') || lower.contains('web') || lower.contains('search_web') || lower.contains('fetch')) {
    return 'web_search';
  }
  if (lower.contains('grep') || lower.contains('find') || lower.contains('glob') || lower.contains('list')) {
    return 'grep';
  }
  if (lower.contains('subagent') || lower.contains('子代理')) {
    return 'subagent';
  }
  if (lower.startsWith('mcp:') || lower.startsWith('mcp__')) {
    return 'mcp__tool';
  }
  return 'tool';
}

/// Extracts likely clickable file paths from markdown/message text (ignoring http/https URLs).
List<String> extractRemoteFilePaths(String text, {int maxPaths = 8}) {
  if (text.isEmpty) return const [];
  final found = <String>[];
  final seen = <String>{};

  void addCandidate(String raw) {
    if (found.length >= maxPaths) return;
    var cleaned = normalizeRemoteFilePath(raw);
    cleaned = cleaned.replaceAll(RegExp(r'[.,;:]+$'), '');
    if (cleaned.isEmpty || cleaned.length > 260) return;
    final lower = cleaned.toLowerCase();
    if (lower.startsWith('http://') || lower.startsWith('https://') || lower.startsWith('mailto:')) return;
    if (seen.add(lower)) {
      found.add(cleaned);
    }
  }

  for (final m in _fileUriPattern.allMatches(text)) {
    final p = Uri.decodeFull(m.group(1) ?? '');
    addCandidate(p);
  }
  for (final m in _winPathPattern.allMatches(text)) {
    addCandidate(m.group(1) ?? '');
  }
  for (final m in _inlineCodePathPattern.allMatches(text)) {
    addCandidate(m.group(1) ?? '');
  }
  return found;
}
