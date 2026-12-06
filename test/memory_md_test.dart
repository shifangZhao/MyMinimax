// memory.md 行格式的解析/覆盖/注入测试（纯逻辑，不依赖文件与数据库）。

import 'package:flutter_test/flutter_test.dart';
import 'package:pocketagent/features/memory/data/memory_md.dart';

const _template = '''# 长期记忆（HOT 层）

> ≤100 行。最常用的用户偏好/事实/模式。由心跳任务定期整理。
> 条目格式：- [类别:键] 内容；键前加 ! 表示用户明确要求。

## 偏好
（暂无）

## 事实
（暂无）

## 模式
（暂无）
''';

void main() {
  group('normalize', () {
    test('中文类别别名映射到英文', () {
      expect(MemoryMd.normalizeCategory('偏好'), 'preference');
      expect(MemoryMd.normalizeCategory('事实'), 'fact');
      expect(MemoryMd.normalizeCategory('注意'), 'notice');
    });

    test('未知或空类别兜底为 fact', () {
      expect(MemoryMd.normalizeCategory(null), 'fact');
      expect(MemoryMd.normalizeCategory('乱七八糟'), 'fact');
    });

    test('key 去掉方括号、冒号与空白', () {
      expect(MemoryMd.normalizeKey(' answer Style '), 'answerStyle');
      expect(MemoryMd.normalizeKey('[a:b]'), 'ab');
      expect(MemoryMd.normalizeKey(''), '');
    });
  });

  group('parse', () {
    test('解析带键、无键与高置信条目', () {
      const md = '''
## 偏好
- [preference:answerStyle] 只给结论
- [preference:!tone] 直接一点
- [fact] 用户养了一只猫
''';
      final entries = MemoryMd.entries(md);
      expect(entries.length, 3);
      expect(entries[0].key, 'answerStyle');
      expect(entries[0].high, isFalse);
      expect(entries[1].key, 'tone');
      expect(entries[1].high, isTrue);
      expect(entries[2].key, '');
      expect(entries[2].id, '');
    });

    test('普通列表行不会被误认为条目', () {
      const md = '## 事实\n- 一条没有方括号的旧格式\n';
      expect(MemoryMd.entries(md), isEmpty);
    });
  });

  group('upsert', () {
    test('新增到对应段落并替换占位', () {
      final result = MemoryMd.upsert(
        _template,
        category: 'preference',
        key: 'answerStyle',
        content: '只给结论',
        high: false,
      );
      expect(result.action, MemoryMdAction.added);
      expect(result.content, contains('## 偏好\n- [preference:answerStyle] 只给结论'));
      expect(result.content, isNot(contains('## 偏好\n（暂无）')));
    });

    test('同类别同键覆盖，不新增行', () {
      final first = MemoryMd.upsert(
        _template,
        category: 'preference',
        key: 'answerStyle',
        content: '只给结论',
        high: false,
      );
      final second = MemoryMd.upsert(
        first.content,
        category: 'preference',
        key: 'answerStyle',
        content: '要展开说明',
        high: false,
      );
      expect(second.action, MemoryMdAction.updated);
      expect(second.content, contains('要展开说明'));
      expect(second.content, isNot(contains('只给结论')));
      expect(RegExp(r'\[preference:answerStyle\]').allMatches(second.content).length, 1);
    });

    test('高置信不会被低置信覆盖', () {
      final first = MemoryMd.upsert(
        _template,
        category: 'notice',
        key: 'prohibitedItems',
        content: '不要用网络用语',
        high: true,
      );
      final second = MemoryMd.upsert(
        first.content,
        category: 'notice',
        key: 'prohibitedItems',
        content: '尽量少用网络用语',
        high: false,
      );
      expect(second.action, MemoryMdAction.keptHigh);
      expect(second.content, first.content);
    });

    test('高置信可以覆盖高置信', () {
      final first = MemoryMd.upsert(
        _template,
        category: 'notice',
        key: 'prohibitedItems',
        content: '不要用网络用语',
        high: true,
      );
      final second = MemoryMd.upsert(
        first.content,
        category: 'notice',
        key: 'prohibitedItems',
        content: '完全不要用网络梗',
        high: true,
      );
      expect(second.action, MemoryMdAction.updated);
      expect(second.content, contains('完全不要用网络梗'));
    });

    test('相同内容不重复写入', () {
      final first = MemoryMd.upsert(
        _template,
        category: 'fact',
        key: 'pets',
        content: '用户养了一只猫',
        high: false,
      );
      final second = MemoryMd.upsert(
        first.content,
        category: 'fact',
        key: 'pets',
        content: '用户养了一只猫',
        high: false,
      );
      expect(second.action, MemoryMdAction.duplicate);
      expect(second.content, first.content);
    });

    test('多段落时插入到正确段落的末尾', () {
      var md = MemoryMd.upsert(
        _template,
        category: 'fact',
        key: 'pets',
        content: '用户养了一只猫',
        high: false,
      ).content;
      md = MemoryMd.upsert(
        md,
        category: 'fact',
        key: 'job',
        content: '用户是后端工程师',
        high: false,
      ).content;
      md = MemoryMd.upsert(
        md,
        category: 'preference',
        key: 'tone',
        content: '直接一点',
        high: false,
      ).content;

      final factSection =
          md.substring(md.indexOf('## 事实'), md.indexOf('## 模式'));
      expect(factSection.indexOf('用户养了一只猫'), greaterThan(0));
      expect(factSection.indexOf('用户是后端工程师'),
          greaterThan(factSection.indexOf('用户养了一只猫')));
      expect(md.indexOf('## 偏好'), lessThan(md.indexOf('## 事实')));
    });
  });

  group('renderForPrompt', () {
    test('去掉标题、说明、占位与空段落', () {
      final rendered = MemoryMd.renderForPrompt(_template);
      expect(rendered, isEmpty);
    });

    test('保留条目并按段落输出', () {
      final md = MemoryMd.upsert(
        _template,
        category: 'preference',
        key: 'answerStyle',
        content: '只给结论',
        high: false,
      ).content;
      final rendered = MemoryMd.renderForPrompt(md);
      expect(rendered, contains('## 偏好'));
      expect(rendered, contains('- [preference:answerStyle] 只给结论'));
      expect(rendered, isNot(contains('# 长期记忆')));
      expect(rendered, isNot(contains('（暂无）')));
      expect(rendered, isNot(contains('## 事实')));
    });
  });

  group('removeLine', () {
    test('删除指定行并压缩多余空行', () {
      final md = MemoryMd.upsert(
        _template,
        category: 'fact',
        key: 'pets',
        content: '用户养了一只猫',
        high: false,
      ).content;
      final entry = MemoryMd.entries(md).single;
      final cleaned = MemoryMd.removeLine(md, entry.lineIndex);
      expect(cleaned, isNot(contains('用户养了一只猫')));
      expect(cleaned, isNot(contains('\n\n\n')));
    });
  });
}
