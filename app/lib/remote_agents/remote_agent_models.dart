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

  /// Compact display name for header / composer capsules (e.g. `4 Carbon`, `6.2 Astra`).
  String get shortDisplayName => formatRemoteShortModelName(displayName);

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

/// Formats a model name into a compact capsule label matching native DSH's `shortModelName`
/// while preserving full names inside model selection lists.
///
/// Examples:
/// - `Gemini 4 Carbon (Medium)` -> `4 Carbon`
/// - `GPT-6.2 Astra` -> `6.2 Astra`
/// - `GPT-5.3-Codex` -> `5.3 Codex`
/// - `Claude Opus 5.5` -> `Opus 5.5`
/// - `DeepSeek-V4-Pro` -> `V4 Pro`
/// - `host-settings` -> `默认模型`
String formatRemoteShortModelName(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return raw;
  final lower = trimmed.toLowerCase();
  if (lower == 'host-settings' || lower == 'default') return '默认模型';

  // Strip trailing effort/tag parentheses like `(Medium)`, `(High)`, `(Thinking)`, `(Preview)`.
  var cleaned = trimmed.replaceFirst(
    RegExp(r'\s*\((?:none|off|minimal|low|medium|high|xhigh|max|ultra|thinking|preview|latest|default)\)\s*$', caseSensitive: false),
    '',
  );
  // Flatten remaining parentheses like `Orchestrator (Carbon)` -> `Orchestrator Carbon`.
  cleaned = cleaned.replaceAll(RegExp(r'[()]'), ' ').trim();

  // Strip leading vendor/family prefix when followed by a meaningful version/codename.
  final stripped = cleaned.replaceFirst(
    RegExp(
      r'^(?:(?:openai|anthropic|google)\s+)?(?:deepseek|gemini|gpt|claude)[-_ ]+',
      caseSensitive: false,
    ),
    '',
  );
  final candidate = stripped.trim();
  // Avoid reducing names like `GPT-4` to a bare single digit `4`.
  final useStripped = candidate.isNotEmpty && RegExp(r'[a-zA-Z\u4e00-\u9fff]').hasMatch(candidate);
  final base = useStripped ? candidate : cleaned;

  final words = base
      .split(RegExp(r'[-_\s]+'))
      .where((w) => w.isNotEmpty)
      .map((w) {
        if (w.length == 1) return w.toUpperCase();
        // Keep acronyms (e.g. `GPT`, `PRO` -> `Pro`, `V4` -> `V4`).
        if (RegExp(r'^[A-Z0-9.]+$').hasMatch(w) && w.length <= 4) return w;
        return w[0].toUpperCase() + w.substring(1);
      })
      .join(' ');
  return words.isEmpty ? trimmed : words;
}

/// Builds a namespaced key for native [DraftStore] so unsent text and attachments
/// are isolated per backend, Antigravity account profile, and conversation.
String remoteAgentDraftKey({
  required RemoteAgentKind kind,
  String? agyBackendId,
  String? conversationId,
}) {
  final suffix = (conversationId != null && conversationId.isNotEmpty) ? conversationId : 'new';
  return switch (kind) {
    RemoteAgentKind.dsh => suffix,
    RemoteAgentKind.codex => 'codex:$suffix',
    RemoteAgentKind.antigravity => 'agy:${(agyBackendId != null && agyBackendId.isNotEmpty) ? agyBackendId : 'antigravity'}:$suffix',
  };
}

/// A single rate-limit / quota window (e.g. 5-hour rolling window or 7-day weekly window).
@immutable
class RemoteQuotaWindow {
  const RemoteQuotaWindow({
    required this.id,
    required this.label,
    required this.windowType,
    this.remainingPercent,
    this.resetsAt,
    this.disabled = false,
    this.description,
  });

  final String id;
  final String label;

  /// Canonical window tag: `'5h'`, `'weekly'`, or custom.
  final String windowType;

  /// Remaining quota percentage in `0..100` (null when unavailable/disabled).
  final int? remainingPercent;
  final DateTime? resetsAt;
  final bool disabled;
  final String? description;

  bool get isLow => !disabled && remainingPercent != null && remainingPercent! <= 20;
  bool get isExhausted => !disabled && remainingPercent != null && remainingPercent! <= 0;

  @override
  bool operator ==(Object other) =>
      other is RemoteQuotaWindow &&
      other.id == id &&
      other.label == label &&
      other.windowType == windowType &&
      other.remainingPercent == remainingPercent &&
      other.resetsAt == resetsAt &&
      other.disabled == disabled &&
      other.description == description;

  @override
  int get hashCode => Object.hash(id, label, windowType, remainingPercent, resetsAt, disabled, description);
}

/// A model group sharing a 5-hour and weekly quota (e.g. `Codex`, `Gemini Models`, `Claude and GPT models`).
@immutable
class RemoteQuotaGroup {
  const RemoteQuotaGroup({
    required this.name,
    this.description,
    this.fiveHour,
    this.weekly,
  });

  final String name;
  final String? description;
  final RemoteQuotaWindow? fiveHour;
  final RemoteQuotaWindow? weekly;

  bool get hasAnyWindow => fiveHour != null || weekly != null;

  @override
  bool operator ==(Object other) =>
      other is RemoteQuotaGroup &&
      other.name == name &&
      other.description == description &&
      other.fiveHour == fiveHour &&
      other.weekly == weekly;

  @override
  int get hashCode => Object.hash(name, description, fiveHour, weekly);
}

/// Normalized live quota snapshot for Codex or Antigravity.
@immutable
class RemoteQuotaSnapshot {
  const RemoteQuotaSnapshot({
    required this.kind,
    this.groups = const [],
    this.planType,
    this.description,
    this.fetchedAt,
    this.unsupported = false,
  });

  final RemoteAgentKind kind;
  final List<RemoteQuotaGroup> groups;
  final String? planType;
  final String? description;
  final DateTime? fetchedAt;

  /// True when the connected host does not yet expose the quota RPC (`METHOD_NOT_ALLOWED`).
  final bool unsupported;

  bool get hasQuota => groups.any((g) => g.hasAnyWindow);

  /// Picks the quota group most relevant to [selectedModelName] (for Antigravity where
  /// Gemini Models and Claude/GPT models have separate buckets).
  RemoteQuotaGroup? primaryGroupForModel(String? selectedModelName) {
    if (groups.isEmpty) return null;
    if (selectedModelName != null && selectedModelName.isNotEmpty) {
      final lower = selectedModelName.toLowerCase();
      final wantsThirdParty = lower.contains('claude') ||
          lower.contains('opus') ||
          lower.contains('sonnet') ||
          lower.contains('haiku') ||
          lower.contains('gpt');
      if (wantsThirdParty) {
        for (final g in groups) {
          final gl = g.name.toLowerCase();
          if (gl.contains('claude') || gl.contains('gpt') || gl.contains('3p')) return g;
        }
      } else if (lower.contains('gemini') ||
          lower.contains('carbon') ||
          lower.contains('neon') ||
          lower.contains('hydrogen') ||
          lower.contains('argon') ||
          lower.contains('orchestrator')) {
        for (final g in groups) {
          if (g.name.toLowerCase().contains('gemini')) return g;
        }
      }
    }
    return groups.first;
  }

  /// Parses `codex.app.call("account/rateLimits/read")` output.
  static RemoteQuotaSnapshot fromCodexJson(Object? raw) {
    final now = DateTime.now();
    if (raw is! Map) {
      return RemoteQuotaSnapshot(kind: RemoteAgentKind.codex, fetchedAt: now);
    }
    final fetchedMs = (raw['fetchedAt'] as num?)?.toInt();
    final fetchedAt = fetchedMs != null && fetchedMs > 0 ? DateTime.fromMillisecondsSinceEpoch(fetchedMs) : now;

    RemoteQuotaWindow? parseWindow(Object? w, {required String id, required String fallbackType, required String label}) {
      if (w is! Map) return null;
      final used = (w['usedPercent'] as num?)?.toDouble();
      final remaining = used == null ? null : (100 - used).round().clamp(0, 100);
      final mins = (w['windowDurationMins'] as num?)?.toInt();
      final type = mins != null
          ? (mins <= 600 ? '5h' : 'weekly')
          : fallbackType;
      final resetsAtSec = (w['resetsAt'] as num?)?.toInt();
      final resetsAt = resetsAtSec != null && resetsAtSec > 0
          ? DateTime.fromMillisecondsSinceEpoch(resetsAtSec < 100000000000 ? resetsAtSec * 1000 : resetsAtSec)
          : null;
      return RemoteQuotaWindow(
        id: id,
        label: label,
        windowType: type,
        remainingPercent: remaining,
        resetsAt: resetsAt,
      );
    }

    RemoteQuotaGroup? parseEntry(Map entry, String fallbackName) {
      final primary = parseWindow(entry['primary'], id: 'codex-5h', fallbackType: '5h', label: '5 小时额度');
      final secondary = parseWindow(entry['secondary'], id: 'codex-weekly', fallbackType: 'weekly', label: '周额度');
      if (primary == null && secondary == null) return null;
      RemoteQuotaWindow? fiveHour;
      RemoteQuotaWindow? weekly;
      for (final w in [?primary, ?secondary]) {
        if (w.windowType == '5h') {
          fiveHour ??= w;
        } else {
          weekly ??= w;
        }
      }
      final name = (entry['limitName'] as String?)?.trim();
      return RemoteQuotaGroup(
        name: (name != null && name.isNotEmpty) ? name : fallbackName,
        fiveHour: fiveHour,
        weekly: weekly,
      );
    }

    final groups = <RemoteQuotaGroup>[];
    String? planType;
    final mainEntry = raw['rateLimits'];
    if (mainEntry is Map) {
      planType = mainEntry['planType'] as String?;
      final g = parseEntry(mainEntry, 'Codex');
      if (g != null) groups.add(g);
    }
    final byId = raw['rateLimitsByLimitId'];
    if (groups.isEmpty && byId is Map) {
      for (final entry in byId.entries) {
        if (entry.value is! Map) continue;
        final map = entry.value as Map;
        planType ??= map['planType'] as String?;
        final g = parseEntry(map, entry.key.toString());
        if (g != null) groups.add(g);
      }
    }

    return RemoteQuotaSnapshot(
      kind: RemoteAgentKind.codex,
      groups: groups,
      planType: planType,
      fetchedAt: fetchedAt,
    );
  }

  /// Parses `agent.acp.call("dsh/quotaStatus")` output (backed by `agy usage --json`).
  static RemoteQuotaSnapshot fromAgyJson(Object? raw) {
    final now = DateTime.now();
    if (raw is! Map) {
      return RemoteQuotaSnapshot(kind: RemoteAgentKind.antigravity, fetchedAt: now);
    }
    final fetchedMs = (raw['fetchedAt'] as num?)?.toInt();
    final fetchedAt = fetchedMs != null && fetchedMs > 0 ? DateTime.fromMillisecondsSinceEpoch(fetchedMs) : now;
    final desc = raw['description'] as String?;
    final rawGroups = raw['groups'];
    final groups = <RemoteQuotaGroup>[];
    if (rawGroups is List) {
      for (final g in rawGroups) {
        if (g is! Map) continue;
        final name = (g['name'] as String?)?.trim() ?? '';
        final gDesc = g['description'] as String?;
        RemoteQuotaWindow? fiveHour;
        RemoteQuotaWindow? weekly;
        final buckets = g['buckets'];
        if (buckets is List) {
          for (final b in buckets) {
            if (b is! Map) continue;
            final windowStr = ((b['window'] as String?) ?? '').toLowerCase();
            final id = (b['id'] as String?) ?? '';
            final disabled = b['disabled'] == true;
            final frac = (b['remainingFraction'] ?? b['remaining_fraction']) as num?;
            final remaining = disabled ? null : (frac != null ? (frac.toDouble() * 100).round().clamp(0, 100) : null);
            final resetRaw = (b['resetTime'] ?? b['reset_time']) as String?;
            final resetsAt = resetRaw != null && resetRaw.isNotEmpty ? DateTime.tryParse(resetRaw)?.toLocal() : null;
            final isFiveHour = windowStr == '5h' || id.contains('5h');
            final win = RemoteQuotaWindow(
              id: id.isNotEmpty ? id : (isFiveHour ? 'agy-5h' : 'agy-weekly'),
              label: isFiveHour ? '5 小时额度' : '周额度',
              windowType: isFiveHour ? '5h' : 'weekly',
              remainingPercent: remaining,
              resetsAt: resetsAt,
              disabled: disabled,
              description: b['description'] as String?,
            );
            if (isFiveHour) {
              fiveHour ??= win;
            } else {
              weekly ??= win;
            }
          }
        }
        if (fiveHour != null || weekly != null) {
          groups.add(
            RemoteQuotaGroup(
              name: name.isNotEmpty ? name : 'Antigravity',
              description: gDesc,
              fiveHour: fiveHour,
              weekly: weekly,
            ),
          );
        }
      }
    }
    return RemoteQuotaSnapshot(
      kind: RemoteAgentKind.antigravity,
      groups: groups,
      description: desc,
      fetchedAt: fetchedAt,
    );
  }
}

/// Formats a quota reset timestamp into a concise Chinese countdown string.
String formatQuotaResetCountdown(DateTime? resetsAt, {DateTime? now}) {
  if (resetsAt == null) return '';
  final refNow = now ?? DateTime.now();
  final diff = resetsAt.difference(refNow);
  if (diff.isNegative || diff.inMinutes < 1) return '即将重置';
  if (diff.inDays >= 1) {
    final days = diff.inDays;
    final hours = diff.inHours % 24;
    return hours > 0 ? '$days天$hours小时后重置' : '$days天后重置';
  }
  final hours = diff.inHours;
  final mins = diff.inMinutes % 60;
  if (hours > 0) {
    return mins > 0 ? '$hours小时$mins分后重置' : '$hours小时后重置';
  }
  return '$mins分钟后重置';
}

/// One time/pinned group in the drawer list, matching native DSH's `DrawerEyebrow` sections.
@immutable
class RemoteConversationSection {
  const RemoteConversationSection({required this.label, required this.items});

  final String label;
  final List<RemoteAgentConversation> items;
}

/// Groups conversations into `置顶`, `今天`, `昨天`, `近 7 天`, and `更早` matching native DSH.
List<RemoteConversationSection> groupRemoteConversationsByDay(
  List<RemoteAgentConversation> conversations, {
  DateTime? now,
}) {
  if (conversations.isEmpty) return const [];
  final refNow = now ?? DateTime.now();
  final todayStart = DateTime(refNow.year, refNow.month, refNow.day);
  final yesterdayStart = todayStart.subtract(const Duration(days: 1));
  final weekStart = todayStart.subtract(const Duration(days: 7));

  final pinned = <RemoteAgentConversation>[];
  final today = <RemoteAgentConversation>[];
  final yesterday = <RemoteAgentConversation>[];
  final last7 = <RemoteAgentConversation>[];
  final older = <RemoteAgentConversation>[];

  for (final c in conversations) {
    if (c.pinned) {
      pinned.add(c);
      continue;
    }
    if (c.updatedAtMs <= 0) {
      older.add(c);
      continue;
    }
    final dt = DateTime.fromMillisecondsSinceEpoch(c.updatedAtMs);
    if (!dt.isBefore(todayStart)) {
      today.add(c);
    } else if (!dt.isBefore(yesterdayStart)) {
      yesterday.add(c);
    } else if (!dt.isBefore(weekStart)) {
      last7.add(c);
    } else {
      older.add(c);
    }
  }

  return [
    if (pinned.isNotEmpty) RemoteConversationSection(label: '置顶', items: pinned),
    if (today.isNotEmpty) RemoteConversationSection(label: '今天', items: today),
    if (yesterday.isNotEmpty) RemoteConversationSection(label: '昨天', items: yesterday),
    if (last7.isNotEmpty) RemoteConversationSection(label: '近 7 天', items: last7),
    if (older.isNotEmpty) RemoteConversationSection(label: '更早', items: older),
  ];
}
