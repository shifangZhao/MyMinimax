import 'package:flutter/material.dart';

import '../../../../app/theme.dart';
import '../../../../shared/widgets/chat_bubble.dart';
import '../../domain/chat_message.dart';
import '../../domain/chat_part.dart';
import 'thinking_block.dart';
import 'tool_run_group.dart';

/// 单盒生长的 assistant turn —— 对齐 AnyCode `AgentView` 的段渲染：
///
/// 一个 turn 只有一个容器，容器内按 [ChatPart] 顺序排列
/// 思考块 / 正文 / 工具执行组，流式期只是同一容器变高，
/// 结束时只翻状态（思考收起、徽章变色），不重排气泡结构。
class AssistantTurnBox extends StatelessWidget {
  const AssistantTurnBox({
    super.key,
    required this.message,
    this.isStreaming = false,
  });

  final ChatMessage message;
  final bool isStreaming;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return RepaintBoundary(
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const AgentAvatar(),
            const SizedBox(width: 8),
            Expanded(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: MediaQuery.of(context).size.width * 0.94,
                ),
                child: Container(
                  decoration: BoxDecoration(
                    color: isDark
                        ? PixelTheme.darkHighElevated
                        : PixelTheme.surfaceElevated,
                    borderRadius: BorderRadius.circular(PixelTheme.radiusLg),
                    border: Border.all(
                      color: isDark
                          ? PixelTheme.darkBorder
                          : PixelTheme.pixelBorder.withValues(alpha: 0.5),
                    ),
                  ),
                  padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                  child: _buildBody(context),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final parts = message.parts;
    if (parts.isEmpty) {
      // 旧消息：没有段结构，退回 thinking + content 两段式
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (message.hasThinking)
            ThinkingBlock(
              thinking: message.thinking!,
              isStreaming: isStreaming,
            ),
          if (message.content.trim().isNotEmpty)
            BubbleMarkdown(
              content: message.content,
              streaming: isStreaming,
            ),
        ],
      );
    }

    // 段序固定：思考 → 正文 → 工具组 → 正文 ……
    final children = <Widget>[];
    for (var i = 0; i < parts.length; i++) {
      final part = parts[i];
      switch (part.kind) {
        case ChatPartKind.thinking:
          children.add(ThinkingBlock(
            thinking: part.text,
            isStreaming: isStreaming && i == parts.length - 1,
          ));
        case ChatPartKind.text:
          final isLast = i == parts.length - 1;
          children.add(Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: BubbleMarkdown(
              content: part.text,
              streaming: isStreaming && isLast,
            ),
          ));
        case ChatPartKind.tool:
          children.add(ToolRunGroup(
            steps: part.steps,
            isStreaming: isStreaming,
          ));
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
  }
}
