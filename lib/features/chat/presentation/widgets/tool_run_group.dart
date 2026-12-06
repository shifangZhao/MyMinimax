import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../../../app/theme.dart';
import '../../domain/chat_part.dart';

/// 工具执行组 —— 与 AnyCode `ToolRunGroup.vue` 对齐：
///
/// - 连续 tool_use 合并为一组，头部显示"执行过程 · N 个步骤"
/// - 运行中：spinner + "执行中 N 项"；结束后："✓" 或 "N 个错误"
/// - running 由 >0 变 0 自动收起；由 0 变 >0 自动展开
/// - 组体左侧竖线缩进，内部每个 step 一行 chip，点击看完整参数与输出
class ToolRunGroup extends StatefulWidget {
  const ToolRunGroup({
    super.key,
    required this.steps,
    this.isStreaming = false,
  });

  final List<ToolStep> steps;
  final bool isStreaming;

  @override
  State<ToolRunGroup> createState() => _ToolRunGroupState();
}

class _ToolRunGroupState extends State<ToolRunGroup> {
  late bool _expanded;
  late int _prevRunning;

  int get _running => widget.steps.where((s) => s.isRunning).length;

  int get _errors => widget.steps.where((s) => s.isError).length;

  @override
  void initState() {
    super.initState();
    _prevRunning = _running;
    // 只有一步且已完成时，默认收起；运行中默认展开
    _expanded = _running > 0;
  }

  @override
  void didUpdateWidget(ToolRunGroup oldWidget) {
    super.didUpdateWidget(oldWidget);
    final now = _running;
    if (_prevRunning > 0 && now == 0) {
      _expanded = false; // 跑完自动收起
    } else if (_prevRunning == 0 && now > 0) {
      _expanded = true; // 新一批开始自动展开
    }
    _prevRunning = now;
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final muted = isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted;
    final border = isDark ? PixelTheme.darkBorderSubtle : PixelTheme.pixelBorder;
    final running = _running;
    final errors = _errors;
    final total = widget.steps.length;

    final statusLabel = running > 0
        ? '执行中 $running 项'
        : (errors > 0 ? '$errors 个错误' : '已完成');

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      decoration: BoxDecoration(
        color: isDark
            ? PixelTheme.darkSurface.withValues(alpha: 0.5)
            : PixelTheme.surface.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              child: Row(
                children: [
                  if (running > 0)
                    const SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(strokeWidth: 1.6),
                    )
                  else if (errors > 0)
                    Icon(Icons.error_outline,
                        size: 14, color: PixelTheme.error)
                  else
                    Icon(Icons.check_circle_outline,
                        size: 14, color: PixelTheme.success),
                  const SizedBox(width: 6),
                  Text(
                    '执行过程 · $total 个步骤',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: isDark
                          ? PixelTheme.darkSecondaryText
                          : PixelTheme.secondaryText,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    statusLabel,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: errors > 0 ? PixelTheme.error : muted,
                    ),
                  ),
                  const Spacer(),
                  Icon(
                    _expanded ? Icons.expand_less : Icons.expand_more,
                    size: 16,
                    color: muted,
                  ),
                ],
              ),
            ),
          ),
          if (_expanded)
            Container(
              margin: const EdgeInsets.only(left: 12, right: 6, bottom: 6),
              padding: const EdgeInsets.only(left: 8),
              decoration: BoxDecoration(
                border: Border(
                  left: BorderSide(
                    color: border,
                    width: 1.5,
                  ),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final step in widget.steps) _ToolChip(step: step),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _ToolChip extends StatelessWidget {
  const _ToolChip({required this.step});

  final ToolStep step;

  IconData get _icon {
    if (step.isRunning) return Icons.play_arrow_rounded;
    switch (step.status) {
      case ToolStepStatus.ok:
        return Icons.check_rounded;
      case ToolStepStatus.error:
        return Icons.close_rounded;
      case ToolStepStatus.denied:
        return Icons.block;
      case ToolStepStatus.cancelled:
        return Icons.pause_rounded;
      case ToolStepStatus.running:
        return Icons.play_arrow_rounded;
    }
  }

  Color get _color {
    if (step.isRunning) return PixelTheme.brandBlue;
    switch (step.status) {
      case ToolStepStatus.ok:
        return PixelTheme.success;
      case ToolStepStatus.error:
        return PixelTheme.error;
      case ToolStepStatus.denied:
        return PixelTheme.warning;
      case ToolStepStatus.cancelled:
        return PixelTheme.textMuted;
      case ToolStepStatus.running:
        return PixelTheme.brandBlue;
    }
  }

  String get _statusText {
    if (step.isRunning) return '执行中';
    if (step.durationMs != null) {
      final ms = step.durationMs!;
      return ms < 1000 ? '${ms}ms' : '${(ms / 1000).toStringAsFixed(1)}s';
    }
    return '';
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final muted = isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted;

    return InkWell(
      onTap: () => _showDetail(context),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 2),
        child: Row(
          children: [
            SizedBox(
              width: 14,
              height: 14,
              child: step.isRunning
                  ? CircularProgressIndicator(
                      strokeWidth: 1.4, color: _color)
                  : Icon(_icon, size: 14, color: _color),
            ),
            const SizedBox(width: 6),
            Text(
              step.name,
              style: TextStyle(
                fontSize: 12,
                fontFamily: 'monospace',
                fontWeight: FontWeight.w600,
                color: isDark ? PixelTheme.darkPrimaryText : PixelTheme.textPrimary,
              ),
            ),
            if (step.argsSummary.isNotEmpty) ...[
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  step.argsSummary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, color: muted),
                ),
              ),
            ] else
              const Spacer(),
            if (_statusText.isNotEmpty) ...[
              const SizedBox(width: 6),
              Text(_statusText,
                  style: TextStyle(fontSize: 11, color: muted)),
            ],
          ],
        ),
      ),
    );
  }

  void _showDetail(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor:
          isDark ? PixelTheme.darkSurface : PixelTheme.surfaceElevated,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.55,
        maxChildSize: 0.9,
        builder: (ctx, controller) => ListView(
          controller: controller,
          padding: const EdgeInsets.all(16),
          children: [
            Row(
              children: [
                Text(
                  step.name,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    fontFamily: 'monospace',
                    color: isDark
                        ? PixelTheme.darkPrimaryText
                        : PixelTheme.textPrimary,
                  ),
                ),
                const Spacer(),
                Text(
                  _statusText.isEmpty ? step.status.name : _statusText,
                  style: TextStyle(fontSize: 12, color: _color),
                ),
              ],
            ),
            if (step.argsFull != null && step.argsFull!.isNotEmpty) ...[
              const SizedBox(height: 14),
              _sectionTitle(ctx, '参数'),
              _codeBlock(step.argsFull!),
            ],
            if (step.output != null && step.output!.trim().isNotEmpty) ...[
              const SizedBox(height: 14),
              _sectionTitle(ctx, '结果'),
              _codeBlock(step.output!),
            ],
            ..._artifactSection(ctx),
          ],
        ),
      ),
    );
  }

  List<Map<String, dynamic>> _artifacts(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    try {
      final obj = jsonDecode(raw);
      if (obj is Map && obj['artifacts'] is List) {
        return (obj['artifacts'] as List)
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
      }
    } catch (_) {}
    return const [];
  }

  List<Widget> _artifactSection(BuildContext ctx) {
    final artifacts = _artifacts(step.data);
    if (artifacts.isEmpty) return const [];
    return [
      const SizedBox(height: 14),
      _sectionTitle(ctx, '产物预览'),
      for (final artifact in artifacts) _artifactTile(artifact),
    ];
  }

  Widget _artifactTile(Map<String, dynamic> artifact) {
    final name = artifact['name']?.toString() ?? '';
    final local = artifact['local']?.toString() ?? '';
    final size = (artifact['size'] as num?)?.toInt() ?? 0;
    final ext = name.toLowerCase().split('.').last;
    const imageExts = {'png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp'};
    const textExts = {'txt', 'csv', 'tsv', 'md', 'json', 'log', 'py'};

    Widget? preview;
    final file = local.isEmpty ? null : File(local);
    if (file != null && file.existsSync()) {
      if (imageExts.contains(ext)) {
        preview = ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: Image.file(
            file,
            height: 180,
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => const SizedBox.shrink(),
          ),
        );
      } else if (textExts.contains(ext)) {
        try {
          if (file.lengthSync() <= 200 * 1024) {
            final content = file.readAsStringSync();
            preview = _codeBlock(
              content.length > 4000 ? content.substring(0, 4000) : content,
            );
          }
        } catch (_) {}
      }
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.insert_drive_file_outlined,
                  size: 14, color: PixelTheme.textMuted),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    fontFamily: 'monospace',
                    color: PixelTheme.textMuted,
                  ),
                ),
              ),
              Text(
                size < 1024
                    ? '${size}B'
                    : '${(size / 1024).toStringAsFixed(1)}KB',
                style: const TextStyle(
                    fontSize: 11, color: PixelTheme.textMuted),
              ),
            ],
          ),
          if (preview != null) ...[
            const SizedBox(height: 6),
            preview,
          ] else ...[
            const SizedBox(height: 4),
            const Text(
              '已写回工作区',
              style: TextStyle(fontSize: 11.5, color: PixelTheme.textMuted),
            ),
          ],
        ],
      ),
    );
  }

  Widget _sectionTitle(BuildContext ctx, String text) {
    final isDark = Theme.of(ctx).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Text(text,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted,
          )),
    );
  }

  Widget _codeBlock(String text) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xFF0F0F1A),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        text,
        style: const TextStyle(
          fontSize: 12,
          height: 1.5,
          fontFamily: 'monospace',
          color: Color(0xFFD5D5E5),
        ),
      ),
    );
  }
}
