import '../domain/chat_message.dart';
import 'prompts/summary_lengths.dart';

/// 滚动摘要的纯逻辑：把「已有摘要 + 新增轮次」合并成一份累积摘要。
///
/// 旧实现只摘要新增批次并直接覆盖旧摘要，第二次压缩后更早的事实就永久
/// 丢失（用户感知为"聊久了记不住"）。这里把合并规则固定下来，便于单测。
class RollingSummary {
  /// 面向对话记忆的摘要提示词（原来的 summarySystemPrompt 是网页文章摘要器，
  /// 关注点完全错位）。
  static const systemPrompt =
      '你是一个对话记忆管理器。你的唯一目标：让一段长对话在被压缩后，仍然'
      '记得用户说过的事实、偏好和约定。只输出摘要本身，不要解释你的做法。';

  /// 生成摘要请求文本。
  ///
  /// [previousSummary] 非空表示这是第二次及以后的压缩，必须把旧摘要一并
  /// 交给模型合并；[messages] 只包含本次新进入压缩窗口的消息。
  static String buildRequest({
    required List<ChatMessage> messages,
    required SummaryLength length,
    String? previousSummary,
  }) {
    final previous = previousSummary?.trim() ?? '';
    final buffer = StringBuffer();

    if (previous.isNotEmpty) {
      buffer.writeln('【已有摘要（之前对话的累积记录，必须保留）】');
      buffer.writeln(previous);
      buffer.writeln();
      buffer.writeln('【新增对话（需要合并进已有摘要）】');
    } else {
      buffer.writeln('【对话内容】');
    }

    for (final msg in messages) {
      buffer.writeln('【${msg.role.name}】: ${msg.content}');
      final thinking = msg.thinking;
      if (thinking != null && thinking.isNotEmpty) {
        buffer.writeln('[思考]: $thinking');
      }
    }

    final spec = resolveSummaryLengthSpec(length);
    buffer.writeln();
    buffer.writeln('【要求】');
    buffer.writeln('1. 输出一份累积摘要：把已有摘要里的事实和新增对话里的事实合并、去重，'
        '不要丢掉任何旧信息。');
    buffer.writeln('2. 必须原样保留可核查的事实：人名/称呼、数字、日期、金额、地点、编号、'
        '账号、偏好、约定、已完成的动作、未完成的任务、用户明确说过的规则或禁忌。'
        '专有名词和数字不要改写。');
    buffer.writeln('3. 新旧信息冲突时保留更新的那条，并注明"已更新"。');
    buffer.writeln('4. 结构固定为两段：先写「## 关键事实」，每条一行、以「- 」开头；'
        '再写「## 对话脉络」，按时间顺序概括。篇幅不够时优先压缩「对话脉络」，'
        '「关键事实」不能删。');
    buffer.writeln('5. 不要编造，不要加入对话中没有出现的信息。');
    buffer.writeln('6. 篇幅目标：约 ${spec.targetCharacters} 字'
        '（${spec.minCharacters}-${spec.maxCharacters} 字）。');

    return buffer.toString();
  }
}
