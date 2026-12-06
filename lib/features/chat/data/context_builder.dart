import '../domain/chat_message.dart';
class ContextBuilder {
  /// 构建系统提示词（不含摘要）
  static String buildSystemPrompt(String basePrompt) {
    return basePrompt;
  }

  /// 构建完整上下文
  static List<Map<String, String>> buildContext({
    required List<ChatMessage> messages,
    String? summary,
  }) {
    // Step 1: 过滤不可用消息；失败/中止的回复留一条 assistant 占位，
    // 否则上一轮未答复的 user 会与下一轮新消息并成同一个 user turn，
    // 模型会把两次输入当成一个请求连着答。
    // Step 2: build context
    // system messages are UI-only (reconnection, etc.)
    // and must not leak into API history
    // tool messages: compacted and injected as user context so the model
    // remembers what happened in previous turns
    final result = <Map<String, String>>[];
    final toolSummaries = <String>[];
    // 被"继续生成"接管的残缺轮次：后继消息 dependsOn 指向它，
    // 这类消息整条跳过（含已标记 completed 的旧片段），避免和续写答案重复。
    final supersededIds = <String>{
      for (final m in messages)
        if (m.dependsOn != null && m.dependsOn!.isNotEmpty) m.dependsOn!,
    };
    for (final m in messages) {
      if (supersededIds.contains(m.id)) continue;
      if (m.content.contains('[[TASK_CARD]]')) continue;
      if (m.streamState == 'paused' || m.streamState == 'failed') {
        if (m.role == MessageRole.assistant) {
          result.add({
            'role': 'assistant',
            'content': _unfinishedTurnNotice(m.streamState),
          });
        }
        continue;
      }
      if (m.isTruncated) continue;
      if (m.role == MessageRole.system) continue;
      if (m.role == MessageRole.tool) {
        toolSummaries.add(_compactToolMessage(m.content));
        continue;
      }
      if (m.content.isNotEmpty) {
        result.add({'role': m.role.name, 'content': m.content});
      }
    }
    // 兜底：请求在首个 chunk 前就失败时，DB 里只有 user 没有 assistant。
    // 这里补一条占位 assistant，保证历史以 assistant 收尾，
    // 下一轮新消息不会再被合并进同一条 user turn。
    if (result.isNotEmpty && result.last['role'] == 'user') {
      result.add({
        'role': 'assistant',
        'content': _unfinishedTurnNotice(null),
      });
    }
    // Inject compacted tool call history as a user message at the end
    // so the model knows what happened in previous turns
    if (toolSummaries.isNotEmpty) {
      result.add({
        'role': 'user',
        'content': '【上一轮工具调用记录】\n${toolSummaries.join('\n')}',
      });
    }

    // Step 3: merge consecutive same-role messages (prevents API 400)
    final merged = <Map<String, String>>[];
    for (final m in result) {
      if (merged.isNotEmpty && merged.last['role'] == m['role']) {
        merged.last = {
          'role': m['role']!,
          'content': '${merged.last['content']}\n\n${m['content']}',
        };
      } else {
        merged.add(m);
      }
    }

    if (summary != null && summary.isNotEmpty) {
      return [
        {'role': 'system', 'content': '【对话历史摘要】以下是你和用户之前的对话要点，请基于这些背景继续交流：\n\n$summary'},
        ...merged,
      ];
    }
    return merged;
  }

  /// 失败/中止回合的占位回复。既保持 user/assistant 交替，
  /// 也明确告诉模型上一轮没有产出、只需回应最新一条用户消息。
  static String _unfinishedTurnNotice(String? streamState) {
    final reason = switch (streamState) {
      'failed' => '请求失败',
      'paused' => '已中止',
      _ => '请求失败或已中止',
    };
    return '（上一轮回复$reason，未生成内容。用户随后发送了新消息，请只回应最新一条用户消息。）';
  }

  /// 压缩工具消息为一行摘要（保留工具名+成功/失败+首行结果）
  ///特殊情况：检测到图片时提取 base64 用于后续渲染显示
  static String _compactToolMessage(String content) {
    // 检测 markdown 图片格式：![静态地图](data:image/png;base64,...)
    final imgMatch = RegExp(r'!\[([^\]]*)\]\(data:image/([^;]+);base64,([^)]+)\)').firstMatch(content);
    if (imgMatch != null) {
      final label = imgMatch.group(1) ?? 'image';
      final mimeType = imgMatch.group(2) ?? 'png';
      final base64 = imgMatch.group(3) ?? '';
      return '![$label](data:image/$mimeType;base64,$base64)';
    }

    // 原压缩逻辑
    final firstLineEnd = content.indexOf('\n');
    final header = firstLineEnd > 0 ? content.substring(0, firstLineEnd) : content;
    // Extract first meaningful output line (skip empty lines)
    String? firstOutput;
    if (firstLineEnd > 0 && firstLineEnd + 1 < content.length) {
      final rest = content.substring(firstLineEnd + 1).trim();
      if (rest.isNotEmpty) {
        // Take first non-empty line, cap at 200 chars
        final lines = rest.split('\n').where((l) => l.trim().isNotEmpty);
        firstOutput = lines.isNotEmpty ? lines.first.trim() : null;
        if (firstOutput != null && firstOutput.length > 200) {
          firstOutput = '${firstOutput.substring(0, 200)}...';
        }
      }
    }
    if (firstOutput != null && firstOutput.isNotEmpty) {
      return '- $header → $firstOutput';
    }
    return '- $header';
  }

  /// 构建历史消息
  static List<Map<String, String>> buildHistory(String summary, List<ChatMessage> recentMessages) {
    return buildContext(messages: recentMessages, summary: summary);
  }

}