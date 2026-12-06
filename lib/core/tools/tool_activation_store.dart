import '../../core/storage/database_helper.dart';
import 'tool_activation_state.dart';
import 'tool_groups.dart';

/// 会话级工具激活状态的读写口。
///
/// 三层：内存缓存（每轮 LLM 调用都要读，必须同步可得）→ `conversations.tool_groups`
/// 列（跨重启/切会话恢复）→ 默认仅 basic。
///
/// 之所以独立成单例而不是挂在 ChatSession 上：executor 只拿得到 conversationId，
/// 而 `execute()` 需要立刻判断工具所属组当前是否可执行——schema 里保留某个工具
/// （为了缓存稳定性）不代表它可执行。
class ToolActivationStore {
  ToolActivationStore._();

  static final ToolActivationStore instance = ToolActivationStore._();

  final Map<String, ToolActivationState> _cache = {};

  /// 读取（必要时从 DB 载入）会话的激活状态。同一会话只查一次库。
  Future<ToolActivationState> load(String conversationId) async {
    final cached = _cache[conversationId];
    if (cached != null) return cached;

    String? raw;
    try {
      raw = await DatabaseHelper.instance.getConversationToolGroups(conversationId);
    } catch (_) {
      // 会话可能尚未落库（新建中），退回 basic，不阻塞对话
      raw = null;
    }
    final state = ToolActivationState.decode(raw);
    _cache[conversationId] = state;
    return state;
  }

  /// 同步读取：只查内存缓存，未载入时视为仅 basic。
  ToolActivationState stateOf(String conversationId) =>
      _cache[conversationId] ?? ToolActivationState();

  Future<void> save(String conversationId, ToolActivationState state) async {
    _cache[conversationId] = state;
    try {
      await DatabaseHelper.instance
          .updateConversationToolGroups(conversationId, state.encode());
    } catch (_) {
      // 持久化失败不影响本轮对话，下次载入退回上一次成功落库的状态
    }
  }

  /// 工具是否当前可见。未知工具（注册表里没有）返回 true，交给 executor 报 unknown。
  Future<bool> isToolActive(String conversationId, String toolName) async {
    final group = ToolGroupRegistry.groupOf(toolName);
    if (group == null) return true;
    if (group == ToolGroup.basic) return true;
    final state = await load(conversationId);
    return state.activeGroups.contains(group);
  }

  /// 该工具所属组（用于生成可纠正的错误提示）。
  String? groupLabelOf(String toolName) => ToolGroupRegistry.groupOf(toolName)?.label;

  /// 会话删除/清空时调用。
  void forget(String conversationId) => _cache.remove(conversationId);

  void clearAll() => _cache.clear();
}
