import 'package:flutter_test/flutter_test.dart';
import 'package:pocketagent/core/tools/amap_tools.dart';
import 'package:pocketagent/core/tools/city_policy_tools.dart';
import 'package:pocketagent/core/tools/mcp_tools.dart';
import 'package:pocketagent/core/tools/memory_tools.dart';
import 'package:pocketagent/core/tools/phone_tools.dart';
import 'package:pocketagent/core/tools/tool_groups.dart';
import 'package:pocketagent/core/tools/tool_registry.dart';
import 'package:pocketagent/core/tools/trend_tools.dart';

/// 工具组归属完整性校验。
///
/// 背景：`registerModule` 对未登记组归属的工具会静默回落到 basic，
/// 而 basic 是每轮都发给模型的常驻组——漏登记不会被发现，只会让
/// 常驻组慢慢变胖。这里把"静默"变成"测试失败"。
void main() {
  setUpAll(() {
    final reg = ToolRegistry.instance;
    reg.init(); // 核心工具（basic / file / generation）
    reg.registerModule(PhoneTools.module);
    reg.registerModule(AmapTools.module);
    reg.registerModule(CityPolicyTools.module);
    reg.registerModule(TrendTools.module);
    reg.registerModule(McpTools.module);
    reg.registerModule(MemoryTools.module);
  });

  test('每个工具都必须显式声明工具组', () {
    final all = ToolRegistry.instance.allTools.map((t) => t.name).toList();
    final unassigned = all
        .where((name) => ToolGroupRegistry.groupOf(name) == null)
        .toList()
      ..sort();
    expect(
      unassigned,
      isEmpty,
      reason: '以下工具没有登记组归属，会被静默塞进 basic：$unassigned',
    );
  });

  test('不得有工具靠兜底落进 basic', () {
    // 比"有没有归属"更强的一条：工具落进 basic 必须是显式声明，
    // 否则改分组映射时误删一行，工具会静默从 map/file 漂到 basic 而无人察觉。
    final fallback = ToolGroupRegistry.fallbackAssigned.toList()..sort();
    expect(
      fallback,
      isEmpty,
      reason: '以下工具靠兜底进了 basic（未在 groupAssignments 里声明）：$fallback',
    );
  });

  test('组归属不得指向 basic 以外的空组', () {
    // 反向校验：每个非 basic 组都至少有一个工具，避免出现"激活了也没用"的空组。
    for (final group in ToolGroup.values) {
      if (group == ToolGroup.basic) continue;
      if (group == ToolGroup.mcp) continue; // MCP 工具运行期动态注册
      expect(
        ToolGroupRegistry.toolNamesInGroup(group),
        isNotEmpty,
        reason: '组「${group.label}」没有任何工具，激活它不会有任何效果',
      );
    }
  });
}
