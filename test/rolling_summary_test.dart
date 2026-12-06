import 'package:flutter_test/flutter_test.dart';
import 'package:pocketagent/features/chat/data/prompts/summary_lengths.dart';
import 'package:pocketagent/features/chat/data/rolling_summary.dart';
import 'package:pocketagent/features/chat/domain/chat_message.dart';

ChatMessage _msg(String role, String content) => ChatMessage(
      id: '$role-${content.hashCode}',
      conversationId: 'test',
      role: role == 'user' ? MessageRole.user : MessageRole.assistant,
      content: content,
      createdAt: DateTime(2026),
    );

void main() {
  test('第二次压缩会把旧摘要一起交给模型合并', () {
    final request = RollingSummary.buildRequest(
      messages: [_msg('user', '新话题：周末去爬山')],
      previousSummary: '项目代号 BLUEBIRD，12 月 20 日上线',
      length: SummaryLength.medium,
    );

    expect(request, contains('【已有摘要'));
    expect(request, contains('BLUEBIRD'));
    expect(request, contains('新话题：周末去爬山'));
    expect(request, contains('累积摘要'));
  });

  test('首次压缩不出现旧摘要段', () {
    final request = RollingSummary.buildRequest(
      messages: [_msg('user', '第一次对话')],
      length: SummaryLength.short,
    );

    expect(request, isNot(contains('【已有摘要')));
    expect(request, contains('第一次对话'));
  });
}
