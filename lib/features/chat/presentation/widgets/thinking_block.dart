import 'package:flutter/material.dart';

import '../../../../app/theme.dart';

/// 思考过程折叠块 —— 与 AnyCode `ThinkingBlock.vue` 对齐：
///
/// - 流式期默认展开，turn 结束自动收起（只翻状态，不做结构重排）
/// - 折叠时不构建正文子树（不是 Offstage / Opacity），长思考零渲染开销
/// - 标题常驻：流式中"思考中…"，结束后"思考" + 首行摘要
class ThinkingBlock extends StatefulWidget {
  const ThinkingBlock({
    super.key,
    required this.thinking,
    this.isStreaming = false,
    this.initiallyExpanded,
  });

  final String thinking;
  final bool isStreaming;

  /// 覆盖默认展开状态（持久化历史里默认收起）
  final bool? initiallyExpanded;

  @override
  State<ThinkingBlock> createState() => _ThinkingBlockState();
}

class _ThinkingBlockState extends State<ThinkingBlock> {
  late bool _expanded;

  @override
  void initState() {
    super.initState();
    _expanded = widget.initiallyExpanded ?? widget.isStreaming;
  }

  @override
  void didUpdateWidget(ThinkingBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 流式结束 → 自动收起；开始流式 → 自动展开
    if (oldWidget.isStreaming != widget.isStreaming) {
      _expanded = widget.isStreaming;
    }
  }

  String get _preview {
    final line = widget.thinking
        .split('\n')
        .map((e) => e.trim())
        .firstWhere((e) => e.isNotEmpty, orElse: () => '');
    if (line.length <= 40) return line;
    return '${line.substring(0, 40)}…';
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final muted = isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted;
    final bodyColor = isDark ? PixelTheme.darkSecondaryText : PixelTheme.secondaryText;

    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      decoration: BoxDecoration(
        color: isDark
            ? PixelTheme.darkSurface.withValues(alpha: 0.6)
            : PixelTheme.surfaceVariant.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: isDark ? PixelTheme.darkBorderSubtle : PixelTheme.pixelBorder,
        ),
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
                  if (widget.isStreaming)
                    const SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(strokeWidth: 1.6),
                    )
                  else
                    Icon(Icons.lightbulb_outline, size: 14, color: muted),
                  const SizedBox(width: 6),
                  Text(
                    widget.isStreaming ? '思考中…' : '思考',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: muted,
                    ),
                  ),
                  if (!_expanded && _preview.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _preview,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: muted),
                      ),
                    ),
                  ] else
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
          // 折叠时正文完全不构建
          if (_expanded)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(10, 0, 10, 9),
              child: Text(
                widget.thinking,
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.55,
                  color: bodyColor,
                  fontFamily: 'monospace',
                ),
              ),
            ),
        ],
      ),
    );
  }
}
