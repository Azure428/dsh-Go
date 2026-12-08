// [custom:remote-agents]
// Native DSH-Go-styled remote workspace file browser (with direct upload),
// out-of-workspace DSH-fallback file preview, and pinch-zoomable image viewer.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/attachments.dart' show attachmentPickerProvider;
import '../../ui/chat/render/code_block.dart';
import '../../ui/chat/render/markdown_body.dart';
import '../../ui/chat/widgets/image_gallery.dart' show ZoomableImage;
import '../../ui/common/app_sheet.dart';
import '../../ui/files/file_glyph.dart';
import '../../ui/theme/theme.dart';
import '../remote_agent_models.dart';
import '../remote_agent_state.dart';

/// Opens the remote workspace file browser in a glass bottom sheet.
Future<void> showRemoteWorkspaceBrowser(
  BuildContext context,
  WidgetRef ref, {
  String initialPath = '',
}) {
  return showAppSheet<void>(
    context,
    glass: true,
    heightFactor: 0.84,
    builder: (ctx) => _RemoteWorkspaceBrowserSheet(initialPath: initialPath),
  );
}

/// Navigates directly to [RemoteFilePreviewPage] for a workspace or chat file path.
Future<void> openRemoteFilePreview(BuildContext context, WidgetRef ref, String path) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => RemoteFilePreviewPage(path: normalizeRemoteFilePath(path)),
    ),
  );
}

/// Opens a full-screen pinch-zoomable viewer for an in-memory image.
Future<void> openRemoteImageViewer(BuildContext context, {required String title, required Uint8List bytes}) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => _RemoteImageViewerPage(title: title, bytes: bytes),
    ),
  );
}

class _RemoteWorkspaceBrowserSheet extends ConsumerStatefulWidget {
  const _RemoteWorkspaceBrowserSheet({this.initialPath = ''});

  final String initialPath;

  @override
  ConsumerState<_RemoteWorkspaceBrowserSheet> createState() => _RemoteWorkspaceBrowserSheetState();
}

class _RemoteWorkspaceBrowserSheetState extends ConsumerState<_RemoteWorkspaceBrowserSheet> {
  late String _currentPath = widget.initialPath;
  List<RemoteFileEntry> _entries = const [];
  bool _loading = true;
  bool _uploading = false;
  bool _truncated = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load(_currentPath));
  }

  Future<void> _load(String path) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res = await ref.read(remoteAgentChatProvider.notifier).listWorkspaceFiles(path: path.isEmpty ? '.' : path);
      if (!mounted) return;
      setState(() {
        _currentPath = res.path;
        _entries = res.entries;
        _truncated = res.truncated;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  Future<void> _uploadFiles() async {
    if (_uploading) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final picked = await ref.read(attachmentPickerProvider).pickFiles();
      if (!mounted) return;
      if (picked.attachments.isEmpty) {
        if (picked.problem != null) {
          messenger?.showSnackBar(SnackBar(content: Text(picked.problem!)));
        }
        return;
      }
      setState(() => _uploading = true);
      final ctrl = ref.read(remoteAgentChatProvider.notifier);
      final uploaded = <String>[];
      for (final file in picked.attachments) {
        final receipt = await ctrl.uploadWorkspaceFile(name: file.name, bytes: file.bytes);
        uploaded.add(receipt.name);
      }
      if (!mounted) return;
      setState(() => _uploading = false);
      if (uploaded.isNotEmpty) {
        messenger?.showSnackBar(
          SnackBar(content: Text('已上传 ${uploaded.length} 个文件到工作区根目录：${uploaded.join('、')}')),
        );
        unawaited(_load(''));
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _uploading = false);
      messenger?.showSnackBar(SnackBar(content: Text('上传失败：$e')));
    }
  }

  List<String> get _segments =>
      _currentPath.isEmpty ? const [] : _currentPath.split('/').where((s) => s.isNotEmpty).toList();

  @override
  Widget build(BuildContext context) {
    final conv = ref.watch(remoteAgentChatProvider.select((s) => s.conversation));
    final scheme = Theme.of(context).colorScheme;
    final rootName = conv?.cwd != null && conv!.cwd!.isNotEmpty ? remoteWorkspaceBasename(conv.cwd!) : '工作区';
    final segments = _segments;

    return SafeArea(
      top: false,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(kSheetGutter, 10, 10, 6),
            child: Row(
              children: [
                Icon(Icons.folder_open_rounded, size: 20, color: scheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '工作区文件 · $rootName',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                      ),
                      if (conv?.cwd != null && conv!.cwd!.isNotEmpty)
                        Text(
                          conv.cwd!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
                        ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '上传文件到工作区',
                  iconSize: 19,
                  onPressed: _uploading ? null : _uploadFiles,
                  icon: _uploading
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.upload_file_rounded),
                ),
                IconButton(
                  tooltip: '刷新',
                  iconSize: 19,
                  onPressed: _loading ? null : () => _load(_currentPath),
                  icon: const Icon(Icons.refresh_rounded),
                ),
                IconButton(
                  tooltip: '关闭',
                  iconSize: 20,
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
          ),

          // Breadcrumbs
          SizedBox(
            height: 36,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: kSheetGutter),
              children: [
                _CrumbPill(
                  label: rootName,
                  active: segments.isEmpty,
                  onTap: () => _load(''),
                ),
                for (var i = 0; i < segments.length; i++) ...[
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 2),
                    child: Icon(Icons.chevron_right_rounded, size: 16, color: scheme.onSurfaceVariant),
                  ),
                  _CrumbPill(
                    label: segments[i],
                    active: i == segments.length - 1,
                    onTap: () => _load(segments.sublist(0, i + 1).join('/')),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 6),

          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                : _error != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.error_outline_rounded, size: 28, color: scheme.error),
                          const SizedBox(height: 8),
                          Text(
                            _error!,
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 13, color: scheme.error),
                          ),
                          const SizedBox(height: 12),
                          FilledButton.tonal(onPressed: () => _load(_currentPath), child: const Text('重试')),
                        ],
                      ),
                    ),
                  )
                : _entries.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text('此目录为空', style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13.5)),
                        const SizedBox(height: 12),
                        FilledButton.tonalIcon(
                          onPressed: _uploading ? null : _uploadFiles,
                          icon: const Icon(Icons.upload_file_rounded, size: 18),
                          label: const Text('传文件到工作区'),
                        ),
                      ],
                    ),
                  )
                : RefreshIndicator(
                    onRefresh: () => _load(_currentPath),
                    child: ListView.builder(
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 20),
                      itemCount: _entries.length + (_truncated ? 1 : 0),
                      itemBuilder: (context, index) {
                        if (index >= _entries.length) {
                          return Padding(
                            padding: const EdgeInsets.all(12),
                            child: Text(
                              '仅显示前 ${_entries.length} 项',
                              textAlign: TextAlign.center,
                              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                            ),
                          );
                        }
                        final entry = _entries[index];
                        return Material(
                          color: Colors.transparent,
                          borderRadius: AppShape.radiusMd,
                          child: InkWell(
                            borderRadius: AppShape.radiusMd,
                            onTap: () {
                              if (entry.isDirectory) {
                                unawaited(_load(entry.relativePath));
                              } else {
                                unawaited(openRemoteFilePreview(context, ref, entry.relativePath));
                              }
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                              child: Row(
                                children: [
                                  FileGlyph(name: entry.name, directory: entry.isDirectory, size: 32),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Text(
                                      entry.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 14, color: scheme.onSurface),
                                    ),
                                  ),
                                  if (!entry.isDirectory && entry.size != null) ...[
                                    const SizedBox(width: 8),
                                    Text(
                                      formatRemoteFileSize(entry.size),
                                      style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
                                    ),
                                  ],
                                  if (entry.isDirectory)
                                    Icon(Icons.chevron_right_rounded, size: 18, color: scheme.onSurfaceVariant),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

class _CrumbPill extends StatelessWidget {
  const _CrumbPill({required this.label, required this.active, required this.onTap});

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = scheme.brightness == Brightness.dark;
    return Center(
      child: Material(
        color: active
            ? scheme.primary.withValues(alpha: isDark ? 0.26 : 0.13)
            : scheme.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(999),
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                color: active ? scheme.primary : scheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Full-screen preview page for a file in the active Codex / Antigravity workspace
/// (or outside the workspace via same-host native DSH fallback).
class RemoteFilePreviewPage extends ConsumerStatefulWidget {
  const RemoteFilePreviewPage({super.key, required this.path});

  final String path;

  @override
  ConsumerState<RemoteFilePreviewPage> createState() => _RemoteFilePreviewPageState();
}

class _RemoteFilePreviewPageState extends ConsumerState<RemoteFilePreviewPage> {
  RemoteFileContent? _content;
  String _accumulatedText = '';
  bool _loading = true;
  bool _loadingMore = false;
  bool _renderMarkdown = true;
  String? _error;

  bool get _isImage => isRemoteImagePath(widget.path);
  bool get _isMarkdown => isRemoteMarkdownPath(widget.path);

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final ctrl = ref.read(remoteAgentChatProvider.notifier);
      final res = _isImage
          ? await ctrl.readWorkspaceFileBytes(widget.path)
          : await ctrl.readWorkspaceFileText(widget.path, offset: 0, limit: 200000);
      if (!mounted) return;
      setState(() {
        _content = res;
        _accumulatedText = res.text ?? '';
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString().replaceFirst(RegExp(r'^RemoteRpcException\([^)]*\):\s*'), '');
      });
    }
  }

  Future<void> _loadMoreText() async {
    final cur = _content;
    if (cur == null || cur.eof || _loadingMore) return;
    setState(() => _loadingMore = true);
    try {
      final nextOffset = cur.usesLinePagination ? (cur.offset + max(cur.lines, 1)) : _accumulatedText.length;
      final next = await ref
          .read(remoteAgentChatProvider.notifier)
          .readWorkspaceFileText(
            cur.absolutePath.isNotEmpty ? cur.absolutePath : widget.path,
            offset: nextOffset,
            limit: 200000,
            forceNativeDsh: cur.usesLinePagination,
          );
      if (!mounted) return;
      setState(() {
        final chunk = next.text ?? '';
        _accumulatedText = cur.usesLinePagination && _accumulatedText.isNotEmpty && chunk.isNotEmpty
            ? '$_accumulatedText\n$chunk'
            : '$_accumulatedText$chunk';
        _content = next;
        _loadingMore = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingMore = false;
        _error = e.toString().replaceFirst(RegExp(r'^RemoteRpcException\([^)]*\):\s*'), '');
      });
    }
  }

  int max(int a, int b) => a > b ? a : b;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final filename = remoteWorkspaceBasename(widget.path);
    final lang = languageForPath(filename);

    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(filename, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15.5)),
            Text(
              _content?.absolutePath.isNotEmpty == true ? _content!.absolutePath : widget.path,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
        actions: [
          if (_isMarkdown && !_loading && _error == null)
            IconButton(
              tooltip: _renderMarkdown ? '查看源码' : '渲染预览',
              onPressed: () => setState(() => _renderMarkdown = !_renderMarkdown),
              icon: Icon(_renderMarkdown ? Icons.code_rounded : Icons.article_outlined),
            ),
          IconButton(
            tooltip: '复制路径',
            onPressed: () {
              final p = _content?.absolutePath.isNotEmpty == true ? _content!.absolutePath : widget.path;
              unawaited(Clipboard.setData(ClipboardData(text: p)));
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制文件路径')));
            },
            icon: const Icon(Icons.link_rounded),
          ),
          if (!_isImage && _accumulatedText.isNotEmpty)
            IconButton(
              tooltip: '复制内容',
              onPressed: () {
                unawaited(Clipboard.setData(ClipboardData(text: _accumulatedText)));
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制文件内容')));
              },
              icon: const Icon(Icons.copy_rounded),
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
          : _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.folder_off_outlined, size: 34, color: scheme.onSurfaceVariant),
                    const SizedBox(height: 12),
                    Text(
                      _error!,
                      textAlign: TextAlign.center,
                      style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13.5, height: 1.5),
                    ),
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 10,
                      children: [
                        OutlinedButton.icon(
                          onPressed: () {
                            unawaited(Clipboard.setData(ClipboardData(text: widget.path)));
                            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制文件路径')));
                          },
                          icon: const Icon(Icons.copy_rounded, size: 16),
                          label: const Text('复制路径'),
                        ),
                        FilledButton.tonal(onPressed: _load, child: const Text('重试')),
                      ],
                    ),
                  ],
                ),
              ),
            )
          : _isImage && _content?.bytes != null
          ? Center(
              child: ZoomableImage(
                child: Image.memory(
                  _content!.bytes!,
                  fit: BoxFit.contain,
                  errorBuilder: (_, e, _) => Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text('无法解码图片: $e', style: TextStyle(color: scheme.error)),
                  ),
                ),
              ),
            )
          : SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 32),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_isMarkdown && _renderMarkdown)
                    MarkdownBody(text: _accumulatedText)
                  else
                    CodeBlock(
                      code: _accumulatedText,
                      language: lang,
                      showLineNumbers: true,
                      replyActions: true,
                    ),
                  if (_content != null && !_content!.eof) ...[
                    const SizedBox(height: 14),
                    Center(
                      child: FilledButton.tonalIcon(
                        onPressed: _loadingMore ? null : _loadMoreText,
                        icon: _loadingMore
                            ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.expand_more_rounded, size: 18),
                        label: Text(_loadingMore ? '加载中…' : '加载更多内容'),
                      ),
                    ),
                  ],
                ],
              ),
            ),
    );
  }
}

class _RemoteImageViewerPage extends StatelessWidget {
  const _RemoteImageViewerPage({required this.title, required this.bytes});

  final String title;
  final Uint8List bytes;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15)),
      ),
      body: Center(
        child: ZoomableImage(
          child: Image.memory(bytes, fit: BoxFit.contain),
        ),
      ),
    );
  }
}
