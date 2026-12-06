import 'package:flutter_test/flutter_test.dart';

import 'package:pocketagent/features/chat/data/chat_repository.dart';

void main() {
  group('ChatRepository.buildInitialMessages 摘要注入', () {
    test('history 里的摘要并入顶层 system blocks，不留下 system 角色', () {
      final messages = ChatRepository.buildInitialMessages(
        systemPrompt: [
          {
            'type': 'text',
            'text': '基础系统提示',
            'cache_control': {'type': 'ephemeral'},
          },
        ],
        history: const [
          {'role': 'system', 'content': '【对话历史摘要】用户在做 Flutter 项目'},
          {'role': 'user', 'content': '继续'},
          {'role': 'assistant', 'content': '好的'},
        ],
      );

      // 只有一条顶层 system 消息
      final systemMessages =
          messages.where((m) => m['role'] == 'system').toList();
      expect(systemMessages.length, 1);

      // 摘要文本确实进了 system content blocks
      final blocks = systemMessages.first['content'] as List;
      expect(
        blocks.any((b) =>
            b is Map && b['text'] == '【对话历史摘要】用户在做 Flutter 项目'),
        isTrue,
      );
      // 原有 cache_control 断点保留
      expect(
        blocks.any((b) =>
            b is Map &&
            b['text'] == '基础系统提示' &&
            b['cache_control'] != null),
        isTrue,
      );

      // 后续历史不含 system 角色（Anthropic messages 不允许）
      expect(messages.skip(1).every((m) => m['role'] != 'system'), isTrue);
      expect(messages.length, 3);
    });

    test('字符串 systemPrompt 与 history system 合并为一条，不重复发送', () {
      final messages = ChatRepository.buildInitialMessages(
        systemPrompt: '系统提示',
        history: const [
          {'role': 'system', 'content': '历史摘要'},
          {'role': 'user', 'content': '你好'},
        ],
      );

      final systemMessages =
          messages.where((m) => m['role'] == 'system').toList();
      expect(systemMessages.length, 1);
      expect(systemMessages.first['content'], contains('历史摘要'));
      expect(systemMessages.first['content'], contains('系统提示'));
    });
  });

  group('恢复断点', () {
    test('用被中断消息 id 查快照，而不是新消息 id', () {
      expect(
        ChatRepository.resolveResumeCheckpointId(
          resumeFromCheckpoint: true,
          resumeCheckpointId: 'truncated_1',
          messageId: 'new_2',
        ),
        'truncated_1',
      );
      // 非恢复模式不查快照
      expect(
        ChatRepository.resolveResumeCheckpointId(
          resumeFromCheckpoint: false,
          resumeCheckpointId: 'truncated_1',
          messageId: 'new_2',
        ),
        isNull,
      );
    });

    test('快照深拷贝并保留 _ctx / _tail 标记', () {
      final apiMessages = <Map<String, dynamic>>[
        {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': '问题'},
            {'type': 'text', 'text': '记忆块', '_ctx': true},
            {'type': 'text', 'text': '时间块', '_tail': true},
          ],
        },
      ];

      final snapshot = ChatRepository.buildCheckpointSnapshot(
        apiMessages,
        partialText: ' 半截回答 ',
      );

      final blocks = snapshot.first['content'] as List;
      expect(blocks.any((b) => b is Map && b['_ctx'] == true), isTrue);
      expect(blocks.any((b) => b is Map && b['_tail'] == true), isTrue);
      expect(snapshot.last['role'], 'assistant');
      expect((snapshot.last['content'] as List).first['text'], '半截回答');

      // 深拷贝：修改快照不应影响原对象
      (blocks[1] as Map)['text'] = 'changed';
      expect((apiMessages.first['content'] as List)[1]['text'], '记忆块');
    });
  });
}
