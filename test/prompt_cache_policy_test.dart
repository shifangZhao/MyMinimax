import 'package:flutter_test/flutter_test.dart';
import 'package:pocketagent/features/chat/data/prompt_cache_policy.dart';

void main() {
  group('sanitizeMessages', () {
    test('剥掉内部标记，保留业务字段', () {
      final messages = [
        {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': '现在几点了？'},
            {'type': 'text', 'text': '【长期记忆】...', '_ctx': true},
          ],
        },
      ];

      final out = sanitizeMessages(messages);
      final blocks = out.first['content'] as List;

      expect(blocks, hasLength(2));
      final ctx = blocks[1] as Map;
      expect(ctx.containsKey('_ctx'), isFalse);
      expect(ctx['text'], '【长期记忆】...');
    });

    test('没有内部标记的消息原样返回，不做拷贝', () {
      final clean = {
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': '三点。'},
        ],
      };

      expect(identical(sanitizeMessages([clean]).first, clean), isTrue);
    });

    test('不修改传入的原始消息', () {
      final block = {'type': 'text', 'text': 'x', '_tail': true};
      final messages = [
        {
          'role': 'user',
          'content': [block],
        },
      ];

      sanitizeMessages(messages);

      expect(block['_tail'], isTrue);
      expect((messages.first['content'] as List).first, same(block));
    });

    test('字符串 content 不受影响', () {
      final messages = [
        {'role': 'user', 'content': '纯文本'},
      ];
      final out = sanitizeMessages(messages);
      expect(out.first['content'], '纯文本');
    });
  });

  group('estimatePromptTokens', () {
    test('按 3 字符 ≈ 1 token 粗估', () {
      expect(
        estimatePromptTokens([
          {'role': 'user', 'content': 'a' * 300},
        ]),
        100,
      );
    });

    test('统计 content block 的 text 和 tool input', () {
      final messages = [
        {
          'role': 'assistant',
          'content': [
            {'type': 'text', 'text': 'a' * 30},
            {
              'type': 'tool_use',
              'input': {'q': 'b' * 27},
            },
          ],
        },
      ];
      // 30 + jsonEncode({"q": "bbb..."}) 的长度，至少覆盖 text 部分
      expect(estimatePromptTokens(messages), greaterThanOrEqualTo(10));
    });
  });

  group('classifyCacheMiss', () {
    final now = DateTime(2026, 12, 4, 17, 0, 0);
    CacheFingerprint fp({int secondsAgo = 10, String tools = 't1', String sys = 's1'}) =>
        CacheFingerprint(
          at: now.subtract(Duration(seconds: secondsAgo)),
          toolsHash: tools,
          systemHash: sys,
        );

    test('无上一轮指纹 → first_request', () {
      expect(
        classifyCacheMiss(
          prev: null,
          now: now,
          toolsHash: 't1',
          systemHash: 's1',
          cacheCreate: 0,
          estimatedTokens: 5000,
        ),
        'first_request',
      );
    });

    test('已知 TTL 且超时 → ttl_expired', () {
      expect(
        classifyCacheMiss(
          prev: fp(secondsAgo: 301, tools: 'old', sys: 'old'),
          now: now,
          toolsHash: 't1',
          systemHash: 's1',
          cacheCreate: 0,
          estimatedTokens: 5000,
          ttlSeconds: 300,
        ),
        'ttl_expired',
      );
    });

    test('TTL 未知的长间隔不判过期', () {
      expect(
        classifyCacheMiss(
          prev: fp(secondsAgo: 7200),
          now: now,
          toolsHash: 't1',
          systemHash: 's1',
          cacheCreate: 0,
          estimatedTokens: 5000,
          ttlSeconds: null,
        ),
        'unknown',
      );
    });

    test('工具变化', () {
      expect(
        classifyCacheMiss(
          prev: fp(tools: 'old'),
          now: now,
          toolsHash: 't1',
          systemHash: 's1',
          cacheCreate: 0,
          estimatedTokens: 5000,
        ),
        'tools_changed',
      );
    });

    test('系统提示变化', () {
      expect(
        classifyCacheMiss(
          prev: fp(sys: 'old'),
          now: now,
          toolsHash: 't1',
          systemHash: 's1',
          cacheCreate: 0,
          estimatedTokens: 5000,
        ),
        'system_changed',
      );
    });

    test('未写入且低于 512 token → prefix_too_short', () {
      expect(
        classifyCacheMiss(
          prev: fp(),
          now: now,
          toolsHash: 't1',
          systemHash: 's1',
          cacheCreate: 0,
          estimatedTokens: 400,
        ),
        'prefix_too_short',
      );
    });

    test('已写入缓存时不再判前缀过短', () {
      expect(
        classifyCacheMiss(
          prev: fp(),
          now: now,
          toolsHash: 't1',
          systemHash: 's1',
          cacheCreate: 100,
          estimatedTokens: 400,
        ),
        'unknown',
      );
    });
  });

  group('mergeUserMessageContent', () {
    test('历史 String map 也能与动态尾巴合并', () {
      final rawBlocks = <Map<String, String>>[
        {'type': 'text', 'text': '第一条'},
      ];
      final extra = <Map<String, dynamic>>[
        {'type': 'text', 'text': '当前时间 10:00', '_tail': true},
      ];

      final merged = mergeUserMessageContent(
        rawBlocks: rawBlocks,
        text: '第二条',
        extra: extra,
      );

      expect(merged, hasLength(2));
      expect(merged.first['text'], '第一条\n\n第二条');
      expect(merged.last['_tail'], isTrue);
    });

    test('没有 text 块时补一个', () {
      final merged = mergeUserMessageContent(
        rawBlocks: [
          {'type': 'image'},
        ],
        text: '看图',
        extra: const [],
      );

      expect(merged.first, {'type': 'text', 'text': '看图'});
    });
  });

  group('cacheTtlSecondsFor', () {
    test('MiniMax 显式缓存返回 300s', () {
      expect(cacheTtlSecondsFor('https://api.minimaxi.com'), 300);
      expect(cacheTtlSecondsFor('https://api.minimax.chat'), 300);
    });

    test('其他网关没有公开 TTL', () {
      expect(cacheTtlSecondsFor('https://api.deepseek.com/anthropic'), isNull);
      expect(cacheTtlSecondsFor(''), isNull);
    });
  });

  group('cacheHashOf', () {
    test('字符串直接取哈希，结构编码后取哈希', () {
      expect(cacheHashOf('abc'), cacheHashOf('abc'));
      expect(cacheHashOf({'a': 1}), cacheHashOf({'a': 1}));
    });
  });
}
