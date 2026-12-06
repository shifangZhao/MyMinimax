import 'dart:convert';

/// 一次请求的缓存指纹，仅用于把"为什么没命中"分桶。
class CacheFingerprint {
  const CacheFingerprint({
    required this.at,
    required this.toolsHash,
    required this.systemHash,
  });

  final DateTime at;
  final String toolsHash;
  final String systemHash;
}

/// 稳定哈希：tools/system 这类结构先编码再取哈希，字符串直接取。
String cacheHashOf(Object? value) =>
    (value is String ? value : jsonEncode(value)).hashCode.toRadixString(16);

/// 发请求前剥掉内部标记（`_ctx` 等），避免把本地字段发给 API。
/// 内部标记只出现在 content block 上；不带标记的消息原样返回，避免无谓拷贝。
List<Map<String, dynamic>> sanitizeMessages(
    List<Map<String, dynamic>> messages) {
  return [for (final msg in messages) sanitizeMessage(msg)];
}

Map<String, dynamic> sanitizeMessage(Map<String, dynamic> msg) {
  final content = msg['content'];
  if (content is! List) return msg;
  var dirty = false;
  final blocks = <dynamic>[];
  for (final block in content) {
    if (block is Map && block.keys.any((k) => k.toString().startsWith('_'))) {
      dirty = true;
      blocks.add({
        for (final e in block.entries)
          if (!e.key.toString().startsWith('_')) e.key: e.value,
      });
    } else {
      blocks.add(block);
    }
  }
  if (!dirty) return msg;
  return {...msg, 'content': blocks};
}

/// 同一角色合并时重建 content：历史 block 常被推断成
/// `List<Map<String,String>>`，必须转成动态 Map 才能追加图片/尾巴。
/// 新文本拼进最后一个 text block（与 ContextBuilder 的 `\n\n` 规则一致）。
List<Map<String, dynamic>> mergeUserMessageContent({
  required List rawBlocks,
  required String text,
  required List<Map<String, dynamic>> extra,
}) {
  final blocks = <Map<String, dynamic>>[
    for (final block in rawBlocks) Map<String, dynamic>.from(block as Map),
  ];
  final textIndex = blocks.lastIndexWhere((b) => b['type'] == 'text');
  if (textIndex >= 0) {
    final textBlock = blocks[textIndex];
    textBlock['text'] = '${textBlock['text']}\n\n$text';
  } else {
    // 与不合并的分支保持一致：文本永远在图片前面
    blocks.insert(0, {'type': 'text', 'text': text});
  }
  blocks.addAll(extra);
  return blocks;
}

/// 粗估 prompt token（中英混排按 3 字符/token），只用于判断是否低于 512 阈值。
int estimatePromptTokens(List<Map<String, dynamic>> messages) {
  var chars = 0;
  for (final m in messages) {
    final content = m['content'];
    if (content is String) {
      chars += content.length;
    } else if (content is List) {
      for (final block in content) {
        if (block is! Map) continue;
        final text = block['text'];
        if (text is String) chars += text.length;
        final input = block['input'];
        if (input != null) chars += jsonEncode(input).length;
      }
    }
  }
  return chars ~/ 3;
}

/// 已知的缓存 TTL：只有 MiniMax 显式缓存公开承诺 5 分钟滑动过期。
/// 其他网关（DeepSeek 等）是自动前缀缓存，过期由服务端淘汰策略决定，
/// 返回 null 表示"没有可断言的 TTL"，归因时不能把长间隔一律判成过期。
int? cacheTtlSecondsFor(String baseUrl) {
  var host = Uri.tryParse(baseUrl)?.host ?? '';
  if (host.isEmpty) {
    host = baseUrl.split('/').first.split('@').last.split(':').first;
  }
  host = host.toLowerCase();
  const miniMaxHosts = <String>[
    'minimaxi.com',
    'minimax.chat',
    'minimax.io',
  ];
  if (miniMaxHosts.any(host.endsWith)) return 300;
  return null;
}

/// 未命中归因。分桶只看本地可观测信号，不猜测服务端状态：
/// - `first_request`：进程内没有上一轮指纹（重启/新会话）
/// - `ttl_expired`：距上次请求超过该网关已知的 TTL（只有 MiniMax 有 300s 契约）
/// - `tools_changed` / `system_changed`：前缀头部变化
/// - `prefix_too_short`：没有写入缓存且估算 token 低于 512 门槛
/// - `unknown`：其余情况（TTL 未知的长间隔、历史被改写、服务端淘汰）
String classifyCacheMiss({
  CacheFingerprint? prev,
  required DateTime now,
  required String toolsHash,
  required String systemHash,
  required int cacheCreate,
  required int estimatedTokens,
  int? ttlSeconds,
}) {
  if (prev == null) return 'first_request';
  if (ttlSeconds != null &&
      now.difference(prev.at).inSeconds > ttlSeconds) {
    return 'ttl_expired';
  }
  if (prev.toolsHash != toolsHash) return 'tools_changed';
  if (prev.systemHash != systemHash) return 'system_changed';
  if (cacheCreate == 0 && estimatedTokens < 512) return 'prefix_too_short';
  return 'unknown';
}
