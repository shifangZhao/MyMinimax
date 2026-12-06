import 'package:flutter/material.dart';

import '../../../../app/theme.dart';

/// 时间轴节点：一个用户轮次。
class TimelineNode {
  const TimelineNode({required this.preview, this.toolSteps = 0});

  /// 首行预览（"（N 个工具步骤）"由组件自行拼上）
  final String preview;
  final int toolSteps;
}

/// 右侧时间轴 —— 对齐 AnyCode `TimelineNav.vue`：
///
/// - 节点数不足 3 个不显示
/// - 有工具步骤的轮次带步骤数角标
/// - 流式期在末尾追加一个呼吸节点
/// - 点击 → onJump(index)，由页面负责滚动定位
class TimelineNav extends StatelessWidget {
  const TimelineNav({
    super.key,
    required this.nodes,
    required this.currentIndex,
    required this.onJump,
    this.isStreaming = false,
  });

  final List<TimelineNode> nodes;
  final int currentIndex;
  final ValueChanged<int> onJump;
  final bool isStreaming;

  @override
  Widget build(BuildContext context) {
    if (nodes.length < 3) return const SizedBox.shrink();

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final idle = isDark ? PixelTheme.darkBorderStrong : PixelTheme.pixelBorder;
    final accent = isDark ? PixelTheme.darkPrimary : PixelTheme.primary;

    return SizedBox(
      width: 26,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          for (var i = 0; i < nodes.length; i++)
            _dot(context, i, i == currentIndex, idle, accent, isDark),
          if (isStreaming) _PulseDot(color: accent),
        ],
      ),
    );
  }

  Widget _dot(BuildContext context, int index, bool active, Color idle,
      Color accent, bool isDark) {
    final node = nodes[index];
    final tip = node.toolSteps > 0
        ? '${node.preview}（${node.toolSteps} 个工具步骤）'
        : node.preview;

    return Tooltip(
      message: tip,
      preferBelow: false,
      child: InkResponse(
        onTap: () => onJump(index),
        radius: 12,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: SizedBox(
            width: 22,
            height: 16,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (node.toolSteps > 0)
                  Text(
                    '${node.toolSteps}',
                    style: TextStyle(
                      fontSize: 9,
                      height: 1,
                      color: active
                          ? accent
                          : (isDark
                              ? PixelTheme.darkTextMuted
                              : PixelTheme.textMuted),
                    ),
                  ),
                const SizedBox(width: 3),
                Container(
                  width: active ? 8 : 5,
                  height: active ? 8 : 5,
                  decoration: BoxDecoration(
                    color: active ? accent : idle,
                    shape: BoxShape.circle,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PulseDot extends StatefulWidget {
  const _PulseDot({required this.color});

  final Color color;

  @override
  State<_PulseDot> createState() => _PulseDotState();
}

class _PulseDotState extends State<_PulseDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller =
        AnimationController(vsync: this, duration: const Duration(seconds: 1))
          ..repeat(reverse: true);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: FadeTransition(
        opacity: Tween<double>(begin: 0.25, end: 1).animate(_controller),
        child: Container(
          width: 6,
          height: 6,
          decoration: BoxDecoration(
            color: widget.color,
            shape: BoxShape.circle,
          ),
        ),
      ),
    );
  }
}
