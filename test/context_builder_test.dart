import 'package:flutter_test/flutter_test.dart';

import 'package:pocketagent/features/chat/data/context_builder.dart';
import 'package:pocketagent/features/chat/domain/chat_message.dart';

ChatMessage _msg(
  MessageRole role,
  String content, {
  String streamState = 'completed',
  bool isTruncated = false,
  String? id,
  String? dependsOn,
}) {
  return ChatMessage(
    id: id ?? '${role.name}_${content.hashCode}_$streamState',
    conversationId: 'c1',
    role: role,
    content: content,
    createdAt: DateTime(2026, 1, 1),
    streamState: streamState,
    isTruncated: isTruncated,
    dependsOn: dependsOn,
  );
}

void main() {
  group('ContextBuilder 失败轮隔离', () {
    test('请求在首个 chunk 前失败：历史只剩 user 时补 assistant 占位', () {
      final history = ContextBuilder.buildContext(messages: [
        _msg(MessageRole.user, '帮我查一下天气'),
      ]);

      expect(history.length, 2);
      expect(history.first['role'], 'user');
      expect(history.last['role'], 'assistant');
      expect(history.last['content'], contains('上一轮回复'));
      // 未答复的旧输入仍保留在上下文里
      expect(history.first['content'], '帮我查一下天气');
    });

    test('失败的 assistant 不进入上下文，但保留占位维持交替', () {
      final history = ContextBuilder.buildContext(messages: [
        _msg(MessageRole.user, '第一问'),
        _msg(MessageRole.assistant, '半截回答',
            streamState: 'failed', isTruncated: true),
      ]);

      expect(history.length, 2);
      expect(history.last['role'], 'assistant');
      expect(history.last['content'], contains('请求失败'));
      // 半截回答不能发给模型
      expect(history.last['content'], isNot(contains('半截回答')));
    });

    test('暂停回合同样以占位收尾', () {
      final history = ContextBuilder.buildContext(messages: [
        _msg(MessageRole.user, '第一问'),
        _msg(MessageRole.assistant, '', streamState: 'paused'),
      ]);

      expect(history.last['role'], 'assistant');
      expect(history.last['content'], contains('已中止'));
    });

    test('正常完整历史不会被插入占位', () {
      final history = ContextBuilder.buildContext(messages: [
        _msg(MessageRole.user, '第一问'),
        _msg(MessageRole.assistant, '第一答'),
      ]);

      expect(history.length, 2);
      expect(history.last['role'], 'assistant');
      expect(history.last['content'], '第一答');
    });

    test('连续两次失败后仍保持 user/assistant 交替', () {
      final history = ContextBuilder.buildContext(messages: [
        _msg(MessageRole.user, '第一问'),
        _msg(MessageRole.assistant, '', streamState: 'failed', isTruncated: true),
        _msg(MessageRole.user, '第二问'),
        _msg(MessageRole.assistant, '', streamState: 'failed', isTruncated: true),
      ]);

      expect(history.map((m) => m['role']).toList(),
          ['user', 'assistant', 'user', 'assistant']);
    });

    test('被"继续生成"接管的旧片段整条跳过，不补占位', () {
      final history = ContextBuilder.buildContext(messages: [
        _msg(MessageRole.user, '写一篇长文', id: 'u1'),
        _msg(MessageRole.assistant, '前半段',
            id: 'p1', streamState: 'paused', isTruncated: true),
        _msg(MessageRole.assistant, '完整的文章',
            id: 'r1', dependsOn: 'p1'),
      ]);

      expect(history.length, 2);
      expect(history.first['role'], 'user');
      expect(history.last['role'], 'assistant');
      expect(history.last['content'], '完整的文章');
    });
  });
}
