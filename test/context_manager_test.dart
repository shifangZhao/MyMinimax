import 'package:flutter_test/flutter_test.dart';
import 'package:pocketagent/features/chat/data/context_manager.dart';

void main() {
  test('默认窗口兜底', () {
    final manager = ContextManager();
    expect(manager.contextLimit, ContextManager.defaultContextLimit);
  });

  test('按 API 预设的 contextWindow 收紧/放宽上限', () {
    final manager = ContextManager();
    manager.setContextLimit(524288);
    expect(manager.contextLimit, 524288 - 7000);

    manager.setContextLimit(131072);
    expect(manager.contextLimit, 131072 - 7000);
  });

  test('非法窗口保持原值', () {
    final manager = ContextManager();
    final before = manager.contextLimit;
    manager.setContextLimit(null);
    manager.setContextLimit(0);
    manager.setContextLimit(-1);
    expect(manager.contextLimit, before);
  });

  test('摘要本身计入上下文用量', () {
    final manager = ContextManager();
    final before = manager.currentTokens;
    manager.setSummary('这是一段会被注入 system 的历史摘要，必须计入窗口。' * 20);
    expect(manager.currentTokens, greaterThan(before));

    final withSummary = manager.currentTokens;
    manager.loadFromMessages(const [], summary: '');
    expect(manager.currentTokens, lessThan(withSummary));

    manager.reset();
    expect(manager.currentTokens, 0);
    expect(manager.summary, isEmpty);
  });
}
