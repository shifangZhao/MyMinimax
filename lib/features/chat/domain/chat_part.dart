/// 对话段模型 —— 一条 assistant 消息（一个 turn）内部的顺序化结构。
///
/// 设计对齐 AnyCode 的 `useMessageSegments`：段是唯一真相源，
/// 流式期与持久化期产出**同构**的段序列，turn 结束时只翻状态、不重排结构，
/// 因此界面上表现为"一个盒子在原地生长"，不会出现气泡拆分/跳动。
///
/// 段类型：
/// - [ChatPartKind.text]     正文
/// - [ChatPartKind.thinking] 思考过程（可折叠）
/// - [ChatPartKind.tool]     工具执行组（连续 tool_use 合并为一段）
library;

import 'dart:convert';

import '../../tools/domain/tool.dart';

enum ChatPartKind { text, thinking, tool }

/// 工具步骤状态。`denied` 表示被危险命令拦截，`cancelled` 表示用户取消。
enum ToolStepStatus { running, ok, error, denied, cancelled }

ToolStepStatus toolStepStatusFromName(String? name) {
  switch (name) {
    case 'running':
      return ToolStepStatus.running;
    case 'ok':
      return ToolStepStatus.ok;
    case 'error':
      return ToolStepStatus.error;
    case 'denied':
      return ToolStepStatus.denied;
    case 'cancelled':
      return ToolStepStatus.cancelled;
    default:
      return ToolStepStatus.ok;
  }
}

/// 单个工具调用步骤。
class ToolStep {
  const ToolStep({
    required this.callId,
    required this.name,
    required this.argsSummary,
    this.argsFull,
    this.status = ToolStepStatus.running,
    this.output,
    this.durationMs,
    this.data,
  });

  final String callId;
  final String name;

  /// 参数摘要（一行，用于 chip 展示）
  final String argsSummary;

  /// 完整参数 JSON（展开时看），已截断保护
  final String? argsFull;

  final ToolStepStatus status;

  /// 结果摘要（成功为 output，失败为错误文本），已截断保护
  final String? output;

  final int? durationMs;

  /// 结构化附加数据（如 Python 产物本地预览路径），JSON 字符串。
  final String? data;

  bool get isRunning => status == ToolStepStatus.running;
  bool get isError =>
      status == ToolStepStatus.error || status == ToolStepStatus.denied;

  ToolStep copyWith({
    String? name,
    String? argsSummary,
    String? argsFull,
    ToolStepStatus? status,
    String? output,
    int? durationMs,
    String? data,
  }) =>
      ToolStep(
        callId: callId,
        name: name ?? this.name,
        argsSummary: argsSummary ?? this.argsSummary,
        argsFull: argsFull ?? this.argsFull,
        status: status ?? this.status,
        output: output ?? this.output,
        durationMs: durationMs ?? this.durationMs,
        data: data ?? this.data,
      );

  Map<String, dynamic> toJson() => {
        'id': callId,
        'n': name,
        'a': argsSummary,
        if (argsFull != null) 'af': argsFull,
        's': status.name,
        if (output != null) 'o': output,
        if (durationMs != null) 'd': durationMs,
        if (data != null) 'x': data,
      };

  factory ToolStep.fromJson(Map<String, dynamic> json) => ToolStep(
        callId: json['id'] as String? ?? '',
        name: json['n'] as String? ?? '',
        argsSummary: json['a'] as String? ?? '',
        argsFull: json['af'] as String?,
        status: toolStepStatusFromName(json['s'] as String?),
        output: json['o'] as String?,
        durationMs: json['d'] as int?,
        data: json['x'] as String?,
      );

  /// 从执行结果构造终态步骤。
  factory ToolStep.fromResult({
    required String callId,
    required String name,
    required String argsSummary,
    String? argsFull,
    required ToolResult result,
  }) =>
      ToolStep(
        callId: callId,
        name: name,
        argsSummary: argsSummary,
        argsFull: argsFull,
        status: _statusOf(result),
        output: _truncate(
            result.success ? result.output : (result.error ?? result.output)),
        durationMs: result.durationMs,
        data: result.data,
      );

  static ToolStepStatus _statusOf(ToolResult result) {
    switch (result.resolvedStatus) {
      case ToolStatus.ok:
        return ToolStepStatus.ok;
      case ToolStatus.denied:
        return ToolStepStatus.denied;
      case ToolStatus.cancelled:
        return ToolStepStatus.cancelled;
      case ToolStatus.error:
        return ToolStepStatus.error;
    }
  }

  static String _truncate(String text, [int max = 4000]) {
    final t = text.trim();
    return t.length <= max ? t : '${t.substring(0, max)}\n…（已截断）';
  }
}

/// 一个段。tool 段内含一组步骤。
class ChatPart {
  const ChatPart({
    required this.kind,
    this.text = '',
    this.steps = const [],
  });

  final ChatPartKind kind;

  /// text / thinking 段的正文
  final String text;

  /// tool 段的步骤组
  final List<ToolStep> steps;

  factory ChatPart.text(String text) =>
      ChatPart(kind: ChatPartKind.text, text: text);

  factory ChatPart.thinking(String text) =>
      ChatPart(kind: ChatPartKind.thinking, text: text);

  factory ChatPart.tool(List<ToolStep> steps) =>
      ChatPart(kind: ChatPartKind.tool, steps: steps);

  bool get isTool => kind == ChatPartKind.tool;

  int get runningCount => steps.where((s) => s.isRunning).length;

  int get errorCount => steps.where((s) => s.isError).length;

  /// 更新组内某一步（按 callId），返回新段。
  ChatPart upsertStep(ToolStep step) {
    final next = <ToolStep>[];
    var found = false;
    for (final s in steps) {
      if (s.callId == step.callId) {
        next.add(step);
        found = true;
      } else {
        next.add(s);
      }
    }
    if (!found) next.add(step);
    return ChatPart.tool(next);
  }

  ChatPart copyWith({String? text, List<ToolStep>? steps}) => ChatPart(
        kind: kind,
        text: text ?? this.text,
        steps: steps ?? this.steps,
      );

  Map<String, dynamic> toJson() => {
        'k': kind.name,
        if (text.isNotEmpty) 't': text,
        if (steps.isNotEmpty) 'p': steps.map((s) => s.toJson()).toList(),
      };

  factory ChatPart.fromJson(Map<String, dynamic> json) {
    final kind = ChatPartKind.values.firstWhere(
      (k) => k.name == json['k'],
      orElse: () => ChatPartKind.text,
    );
    final rawSteps = json['p'];
    return ChatPart(
      kind: kind,
      text: json['t'] as String? ?? '',
      steps: rawSteps is List
          ? rawSteps
              .whereType<Map>()
              .map((e) => ToolStep.fromJson(Map<String, dynamic>.from(e)))
              .toList()
          : const [],
    );
  }
}

/// 段序列的编解码与工具段合并规则。
class ChatParts {
  ChatParts._();

  /// 追加一个工具步骤：若末段就是 tool 段则续写（连续 tool_use 合并成组），
  /// 否则新开一段。text / thinking 会自然打断工具组。
  static List<ChatPart> appendToolStep(List<ChatPart> parts, ToolStep step) {
    final next = List<ChatPart>.of(parts);
    if (next.isNotEmpty && next.last.isTool) {
      next[next.length - 1] = next.last.upsertStep(step);
    } else {
      next.add(ChatPart.tool([step]));
    }
    return next;
  }

  /// 更新已在组内的某个步骤（按 callId 全量查找）。
  static List<ChatPart> updateToolStep(
      List<ChatPart> parts, ToolStep step) {
    final next = List<ChatPart>.of(parts);
    for (var i = next.length - 1; i >= 0; i--) {
      if (next[i].isTool && next[i].steps.any((s) => s.callId == step.callId)) {
        next[i] = next[i].upsertStep(step);
        return next;
      }
    }
    return appendToolStep(next, step);
  }

  /// 流式快照：已提交段 + 正在生成的 thinking/text 尾部。
  static List<ChatPart> withLiveTail(
    List<ChatPart> committed, {
    String thinking = '',
    String text = '',
  }) {
    final parts = List<ChatPart>.of(committed);
    if (thinking.trim().isNotEmpty) parts.add(ChatPart.thinking(thinking));
    if (text.trim().isNotEmpty) parts.add(ChatPart.text(text));
    return parts;
  }

  /// 把所有 text 段拼成纯文本正文（用于持久化的 `content` 字段）。
  static String textOf(List<ChatPart> parts, {String liveText = ''}) {
    final buf = StringBuffer();
    for (final p in parts) {
      if (p.kind == ChatPartKind.text && p.text.trim().isNotEmpty) {
        if (buf.isNotEmpty) buf.write('\n\n');
        buf.write(p.text.trim());
      }
    }
    if (liveText.trim().isNotEmpty) {
      if (buf.isNotEmpty) buf.write('\n\n');
      buf.write(liveText.trim());
    }
    return buf.toString();
  }

  /// 最后一个 thinking 段的正文（兼容旧字段 `thinking`）。
  static String? lastThinkingOf(List<ChatPart> parts, {String live = ''}) {
    if (live.trim().isNotEmpty) return live;
    for (var i = parts.length - 1; i >= 0; i--) {
      final p = parts[i];
      if (p.kind == ChatPartKind.thinking && p.text.trim().isNotEmpty) {
        return p.text;
      }
    }
    return null;
  }

  static int toolStepCount(List<ChatPart> parts) => parts
      .where((p) => p.isTool)
      .fold<int>(0, (sum, p) => sum + p.steps.length);

  static bool hasRunningTool(List<ChatPart> parts) =>
      parts.any((p) => p.isTool && p.runningCount > 0);

  static String encode(List<ChatPart> parts) =>
      jsonEncode(parts.map((p) => p.toJson()).toList());

  static List<ChatPart> decode(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map>()
          .map((e) => ChatPart.fromJson(Map<String, dynamic>.from(e)))
          .toList();
    } catch (_) {
      return const [];
    }
  }
}

/// 工具执行事件 —— 从 Agent 循环推给 UI 的实时信号。
class ToolStepEvent {
  const ToolStepEvent({
    required this.callId,
    required this.toolName,
    required this.argsSummary,
    this.argsFull,
    this.parts = const [],
    this.result,
  });

  final String callId;
  final String toolName;
  final String argsSummary;
  final String? argsFull;

  /// 事件发生时的整段快照，UI 直接替换即可。
  final List<ChatPart> parts;

  /// null 表示刚开始执行
  final ToolResult? result;

  bool get isStart => result == null;
}
