// ignore_for_file: avoid_print

// 长会话压缩"忘事"的实机验证。
//
// 运行方式（key 不落盘、不打印）：
//   $env:DEEPSEEK_API_KEY = '<key>'
//   flutter test test/long_session_summary_live_test.dart
//
// 测试内容：
// 1) 用真实的 ContextManager 验证压缩触发点（纯计算，无需网络）。
// 2) 用真实模型对比两种滚动摘要流程：
//    - old：第二次压缩只摘要新批次，直接覆盖旧摘要（修复前的行为）
//    - new：把旧摘要一起交给模型合并（RollingSummary）
//    然后只把第二次摘要交给模型提问，检查第一批对话里的关键事实是否还在。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pocketagent/core/api/llm_client.dart';
import 'package:pocketagent/features/chat/data/context_manager.dart';
import 'package:pocketagent/features/chat/data/prompts/summary_lengths.dart';
import 'package:pocketagent/features/chat/data/rolling_summary.dart';
import 'package:pocketagent/features/chat/domain/chat_message.dart';

const _secret = 'ZEBRA-7391-QQ';
const _deployDate = '2026-12-20';
const _city = '上海';

ChatMessage _msg(String role, String content, int minute) => ChatMessage(
      id: '$role-$minute',
      conversationId: 'live',
      role: role == 'user' ? MessageRole.user : MessageRole.assistant,
      content: content,
      createdAt: DateTime(2026, 1, 1, 0, minute),
    );

/// 修复前 chat_page._generateAndSaveSummary 的提示词（只摘要本批消息）。
String _legacyRequest(List<ChatMessage> messages) {
  final content = StringBuffer();
  for (final msg in messages) {
    content.writeln('【${msg.role.name}】: ${msg.content}');
  }
  return '将以下对话压缩为摘要，供后续对话参考。保留：用户意图、已完成操作、重要结论。\n\n'
      '${formatPresetLengthGuidance(SummaryLength.medium)}\n\n'
      '【对话内容】\n${content.toString()}';
}

const _legacySystemPrompt =
    'You are a precise summarization engine.\n'
    'Follow the user instructions in <instructions> exactly.\n'
    'Never mention sponsors/ads/promos or that they were skipped or ignored.\n';

Future<String> _summarize(
  LlmClient client, {
  required String systemPrompt,
  required String request,
}) {
  return client.chatCollect(
    request,
    systemPrompt: systemPrompt,
    temperature: 0,
    maxTokens: 2048,
  );
}

Future<String> _ask(LlmClient client, String summary) {
  return client.chatCollect(
    '根据下面这份对话摘要回答问题。只回答摘要里明确写到的内容；'
    '没写就说"不知道"。\n\n'
    '问题：用户的项目代号是什么？部署日期是哪天？在哪个城市？\n\n'
    '摘要：\n$summary',
    systemPrompt: '你只根据给定摘要回答，不要编造。',
    temperature: 0,
    maxTokens: 512,
  );
}

void main() {
  test('压缩触发点：按预设窗口减 7000 后 75% 触发', () {
    final manager = ContextManager();
    manager.setContextLimit(12000);
    expect(manager.contextLimit, 5000);

    manager.confirmMessage(_msg('user', 'x' * 6000, 0));
    expect(manager.needsSummary, isTrue);
  });

  final apiKey = Platform.environment['DEEPSEEK_API_KEY'] ?? '';
  final baseUrl =
      Platform.environment['DEEPSEEK_BASE_URL'] ?? 'https://api.deepseek.com/anthropic';

  test(
    'LIVE: 第二次压缩后，第一批的关键事实是否还在',
    () async {
      final client = LlmClient(
        apiKey: apiKey,
        baseUrl: baseUrl,
        model: Platform.environment['DEEPSEEK_MODEL'] ?? 'deepseek-flash',
        protocol: LlmProtocol.anthropic,
      );

      final batch1 = [
        _msg('user',
            '先记住三件事：我的项目代号是 $_secret，计划 $_deployDate 上线，服务器在$_city。后面我会说很多别的，别忘。',
            1),
        _msg('assistant', '记住了：代号 $_secret，$_deployDate 上线，服务器$_city。', 2),
        _msg('user', '接下来聊聊周末安排，我想去爬山，顺便买点水果。', 3),
        _msg('assistant', '爬山不错，记得带水和防晒。水果可以买香蕉和橙子。', 4),
      ];
      final batch2 = [
        _msg('user', '今天午饭吃了牛肉面，有点咸。', 5),
        _msg('assistant', '下次可以让店家少放盐。', 6),
        _msg('user', '下午看了会儿书，讲的是海洋生物。', 7),
        _msg('assistant', '海洋生物挺有意思，鲸鱼那章尤其好看。', 8),
        _msg('user', '晚上准备早点睡，明天要开会。', 9),
        _msg('assistant', '早点休息，会议材料提前准备好。', 10),
      ];

      // 第一次压缩：两种流程一致。
      final summary1 = await _summarize(
        client,
        systemPrompt: _legacySystemPrompt,
        request: _legacyRequest(batch1),
      );

      // 修复前：第二次压缩只看到 batch2，旧摘要被覆盖。
      final legacySummary2 = await _summarize(
        client,
        systemPrompt: _legacySystemPrompt,
        request: _legacyRequest(batch2),
      );
      // 修复后：旧摘要 + 新批次一起合并。
      final mergedSummary2 = await _summarize(
        client,
        systemPrompt: RollingSummary.systemPrompt,
        request: RollingSummary.buildRequest(
          messages: batch2,
          previousSummary: summary1,
          length: SummaryLength.medium,
        ),
      );

      final legacyAnswer = await _ask(client, legacySummary2);
      final mergedAnswer = await _ask(client, mergedSummary2);

      print('\n===== 第一次摘要 =====\n$summary1');
      print('\n===== 旧流程第二次摘要（会忘） =====\n$legacySummary2');
      print('\n===== 新流程第二次摘要（累积） =====\n$mergedSummary2');
      print('\n===== 只给旧摘要的问答 =====\n$legacyAnswer');
      print('\n===== 只给新摘要的问答 =====\n$mergedAnswer');

      expect(summary1.contains(_secret), isTrue,
          reason: '第一次摘要应保留代号，否则测试前提不成立');
      expect(legacySummary2.contains(_secret), isFalse,
          reason: '旧流程只摘要新批次，第一次的事实不可能出现在第二次摘要里');
      expect(mergedSummary2.contains(_secret), isTrue,
          reason: '新流程应把旧摘要一起合并');
      expect(mergedSummary2.contains(_deployDate), isTrue);
      expect(mergedSummary2.contains(_city), isTrue);

      expect(legacyAnswer.contains(_secret), isFalse,
          reason: '旧流程下模型应已忘记第一批的关键事实');
      expect(mergedAnswer.contains(_secret), isTrue,
          reason: '新流程下模型应仍记得第一批的关键事实');
      expect(mergedAnswer.contains(_deployDate), isTrue);
    },
    timeout: const Timeout(Duration(minutes: 5)),
    skip: apiKey.isEmpty,
  );
}
