import '../domain/chat_message.dart';
import 'prompts/summary_lengths.dart';

/// 上下文管理器 - 跟踪 token 使用量并在达到阈值时触发摘要
class ContextManager {

  ContextManager({this.contextLimit = defaultContextLimit});

  /// 兜底上下文窗口：当 API 预设没有填 contextWindow 时使用。
  /// 具体值以预设里的 contextWindow 为准（见 setContextLimit）。
  static const int defaultContextLimit = 197800;

  /// 触发摘要的阈值（百分比）
  static const double summaryThreshold = 0.75;

  /// 系统提示词预估 token 数（固定开销）
  static const int systemPromptEstimate = 2000;

  /// 当前上下文限制（由 API 预设的 contextWindow 驱动）
  int contextLimit;

  /// 当前 token 使用量
  int currentTokens = 0;

  /// 已生成的历史摘要。它会作为 system 消息随请求发送，必须计入用量，
  /// 否则"压缩后"的估算会偏低，摘要本身把窗口顶满时不会被发现。
  String _summary = '';

  String get summary => _summary;

  /// 更新摘要并重新计算用量。
  void setSummary(String summary) {
    if (_summary == summary) return;
    _summary = summary;
    currentTokens = calculateTotalTokens();
  }

  /// 消息列表（用于计算）
  final List<ChatMessage> _messages = [];

  /// 应用 API 预设的上下文窗口；传 null/非正数时保持兜底值。
  /// 预留 5k 给回复与系统提示，避免把窗口顶满。
  void setContextLimit(int? window) {
    if (window == null || window <= 0) return;
    final effective = window - 7000;
    if (effective <= 0 || effective == contextLimit) return;
    contextLimit = effective;
    currentTokens = calculateTotalTokens();
  }

  /// 计算单条消息的 token 数（粗略估算）
  /// 中文约 1.5-2 字符/token，英文约 3-4 字符/token
  int estimateMessageTokens(ChatMessage msg) {
    final buffer = StringBuffer(msg.content);
    final thinking = msg.thinking;
    if (thinking != null && thinking.isNotEmpty) {
      buffer.write(thinking);
    }
    return estimateTextTokens(buffer.toString());
  }

  /// 估算一段文本的 token 数。
  int estimateTextTokens(String text) {
    int charCount = 0;
    for (final char in text.codeUnits) {
      if (char > 127) {
        charCount += 2; // CJK 等宽字符
      } else {
        charCount += 1;
      }
    }
    // 保守估算：÷3.0 token/chars + 15% JSON/block 结构开销
    return (charCount / 3.0 * 1.15).round();
  }

  /// 计算当前总 token 使用量
  int calculateTotalTokens({
    List<Map<String, String>>? history,
  }) {
    int total = systemPromptEstimate; // 系统提示词固定开销

    // 历史摘要会作为 system 消息发送
    if (_summary.isNotEmpty) {
      total += estimateTextTokens(_summary);
    }

    // 加上历史消息
    for (final msg in _messages) {
      total += estimateMessageTokens(msg);
    }

    // 加上 pending 消息
    for (final msg in _pendingMessages) {
      total += estimateMessageTokens(msg);
    }

    return total;
  }

  /// 待发送的消息（还未加入 _messages）
  final List<ChatMessage> _pendingMessages = [];

  /// 添加待发送消息（不立即计入，避免重复计算）
  void addPendingMessage(ChatMessage msg) {
    _pendingMessages.add(msg);
  }

  /// 确认消息（从 pending 移到正式列表）
  void confirmMessage(ChatMessage msg) {
    _pendingMessages.removeWhere((m) => m.id == msg.id);
    _messages.add(msg);
    currentTokens = calculateTotalTokens();
  }

  /// 取消待发送消息
  void cancelPendingMessage(String msgId) {
    _pendingMessages.removeWhere((m) => m.id == msgId);
  }

  /// 获取当前使用率（0.0 - 1.0）
  double get usageRate {
    return currentTokens / contextLimit;
  }

  /// 是否达到需要摘要的阈值
  bool get needsSummary {
    return usageRate >= summaryThreshold;
  }

  /// 获取剩余可用 token 数
  int get remainingTokens {
    return contextLimit - currentTokens;
  }

  /// 是否可以发送新消息（考虑 pending 消息）
  bool canSendMessage(ChatMessage newMsg) {
    final estimated = estimateMessageTokens(newMsg);
    return (currentTokens + estimated) < contextLimit * 0.95; // 留 5% buffer
  }

  /// 获取需要摘要的消息范围（从最早的消息开始）
  List<ChatMessage> getMessagesNeedingSummary() {
    return List.from(_messages);
  }

  /// 获取上下文使用情况的描述
  String getUsageDescription() {
    return '$currentTokens / $contextLimit tokens (${(usageRate * 100).toStringAsFixed(1)}%)';
  }

  /// 清除已摘要的消息，保留最近的消息
  void clearSummarizedMessages(int keepCount) {
    if (_messages.length > keepCount) {
      _messages.removeRange(0, _messages.length - keepCount);
      currentTokens = calculateTotalTokens();
    }
  }

  /// 重置上下文
  void reset() {
    _messages.clear();
    _pendingMessages.clear();
    _summary = '';
    currentTokens = 0;
  }

  /// 根据当前 token 使用量推荐摘要长度级别
  SummaryLength get recommendedSummaryLength {
    final total = calculateTotalTokens();
    if (total < 10000) return SummaryLength.short;
    if (total < 25000) return SummaryLength.medium;
    if (total < 60000) return SummaryLength.long;
    if (total < 100000) return SummaryLength.xl;
    return SummaryLength.xxl;
  }

  /// 从数据库加载历史消息
  void loadFromMessages(List<ChatMessage> messages, {String? summary}) {
    _messages.clear();
    _messages.addAll(messages);
    if (summary != null) _summary = summary;
    currentTokens = calculateTotalTokens();
  }

  /// 获取上下文状态描述
  ContextStatus getStatus() {
    final total = calculateTotalTokens();
    final rate = contextLimit > 0 ? total / contextLimit : 0.0;

    String status;
    if (rate < 0.5) {
      status = '充足';
    } else if (rate < 0.75) {
      status = '良好';
    } else if (rate < 0.9) {
      status = '偏紧';
    } else {
      status = '危险';
    }

    return ContextStatus(
      usedTokens: total,
      limitTokens: contextLimit,
      usageRate: rate,
      status: status,
      needsSummary: rate >= summaryThreshold,
    );
  }
}

/// 上下文状态
class ContextStatus {

  ContextStatus({
    required this.usedTokens,
    required this.limitTokens,
    required this.usageRate,
    required this.status,
    required this.needsSummary,
  });
  final int usedTokens;
  final int limitTokens;
  final double usageRate;
  final String status;
  final bool needsSummary;

  String get description => '$usedTokens / $limitTokens (${(usageRate * 100).toStringAsFixed(1)}%)';
}