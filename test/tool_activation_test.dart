import 'package:flutter_test/flutter_test.dart';
import 'package:pocketagent/core/tools/tool_activation_state.dart';
import 'package:pocketagent/core/tools/tool_activation_store.dart';
import 'package:pocketagent/core/tools/tool_groups.dart';
import 'package:pocketagent/core/tools/tool_registry.dart';

void main() {
  setUpAll(() {
    // 手工填充组归属（运行期由各 ToolModule 的 groupAssignments 注册）
    ToolGroupRegistry.register('getCurrentTime', ToolGroup.basic);
    ToolGroupRegistry.register('fetchUrl', ToolGroup.basic);
    ToolGroupRegistry.register('readFile', ToolGroup.file);
    ToolGroupRegistry.register('python_run', ToolGroup.file);
    ToolGroupRegistry.register('plan_driving_route', ToolGroup.map);
    ToolGroupRegistry.register('task_set', ToolGroup.phone);
    ToolGroupRegistry.register('trend_query', ToolGroup.trend);
  });

  group('ToolActivationState · 序列化', () {
    test('encode/decode 往返（保持激活顺序）', () {
      final state = ToolActivationState(groups: {ToolGroup.map, ToolGroup.file});
      final raw = state.encode();
      expect(raw, 'a:map,file;s:map,file');

      final back = ToolActivationState.decode(raw);
      expect(back.activeGroups, {ToolGroup.map, ToolGroup.file});
      expect(back.schemaGroups, [ToolGroup.map, ToolGroup.file]);
    });

    test('停用后 schema 组保留，重启不缩短 tools 数组', () {
      final state = ToolActivationState(groups: {ToolGroup.map, ToolGroup.file});
      state.removeGroups({ToolGroup.map});

      final back = ToolActivationState.decode(state.encode());
      expect(back.activeGroups, {ToolGroup.file});
      expect(back.schemaGroups, [ToolGroup.map, ToolGroup.file]);
    });

    test('旧格式（单列表）视为可执行组与 schema 组相同', () {
      final back = ToolActivationState.decode('map,file');
      expect(back.activeGroups, {ToolGroup.map, ToolGroup.file});
      expect(back.schemaGroups, [ToolGroup.map, ToolGroup.file]);
    });

    test('中途激活只追加到尾部，不改变已有顺序', () {
      final state = ToolActivationState(groups: {ToolGroup.map});
      state.addGroups({ToolGroup.file});
      state.addGroups({ToolGroup.map});
      expect(state.schemaGroups, [ToolGroup.map, ToolGroup.file]);
      expect(ToolActivationState.decode(state.encode()).schemaGroups,
          [ToolGroup.map, ToolGroup.file]);
    });

    test('空串/null/basic 都退化为仅 basic', () {
      expect(ToolActivationState.decode(null).activeGroups, isEmpty);
      expect(ToolActivationState.decode('').activeGroups, isEmpty);
      expect(ToolActivationState.decode('basic').activeGroups, isEmpty);
      expect(ToolActivationState.decode(null).schemaGroups, isEmpty);
    });

    test('不认识的组名被忽略，不抛错', () {
      final state = ToolActivationState.decode('map,browser,express,file');
      expect(state.activeGroups, {ToolGroup.map, ToolGroup.file});
      expect(state.schemaGroups, [ToolGroup.map, ToolGroup.file]);
    });

    test('basic 组工具恒可用，其他组需激活', () {
      final state = ToolActivationState();
      expect(state.isToolActive('getCurrentTime'), isTrue);
      expect(state.isToolActive('readFile'), isFalse);
      expect(state.isToolActive('不存在的工具'), isFalse);

      state.addGroups({ToolGroup.file});
      expect(state.isToolActive('readFile'), isTrue);
      expect(state.isToolActive('trend_query'), isFalse);
    });

    test('activeToolNames 只含 basic + 已激活组', () {
      final state = ToolActivationState(groups: {ToolGroup.file});
      expect(
        state.activeToolNames,
        {'getCurrentTime', 'fetchUrl', 'readFile', 'python_run'},
      );
    });
  });

  group('ToolRegistry.processActivateTools', () {
    final registry = ToolRegistry.instance;

    test('激活与停用', () {
      final r1 = registry.processActivateTools(['map', 'file'], ToolActivationState());
      expect(r1.state.activeGroups, {ToolGroup.map, ToolGroup.file});
      expect(r1.added, ['map', 'file']);

      final r2 = registry.processActivateTools(['-map'], r1.state);
      expect(r2.state.activeGroups, {ToolGroup.file});
      expect(r2.state.schemaGroups, [ToolGroup.map, ToolGroup.file]);
      expect(r2.removed, ['map']);
    });

    test('重新激活已停用的组不改变 schema 顺序', () {
      final start = registry.processActivateTools(['map', 'file'], ToolActivationState()).state;
      final off = registry.processActivateTools(['-map'], start).state;
      final on = registry.processActivateTools(['map'], off).state;

      expect(on.activeGroups, {ToolGroup.map, ToolGroup.file});
      expect(on.schemaGroups, [ToolGroup.map, ToolGroup.file]);
      expect(on.encode(), contains('s:map,file'));
    });

    test('同一条消息里先停用再启用，互不干扰', () {
      final start = ToolActivationState(groups: {ToolGroup.map});
      final outcome = registry.processActivateTools(['-map', 'trend'], start);
      expect(outcome.state.activeGroups, {ToolGroup.trend});
      expect(outcome.state.schemaGroups, [ToolGroup.map, ToolGroup.trend]);
    });

    test('空数组重置为仅 basic，但不缩短 schema', () {
      final start = ToolActivationState(groups: {ToolGroup.map, ToolGroup.file});
      final outcome = registry.processActivateTools([], start);
      expect(outcome.state.activeGroups, isEmpty);
      expect(outcome.state.schemaGroups, [ToolGroup.map, ToolGroup.file]);
      expect(outcome.describe(), contains('仅 basic'));
    });

    test('超过 3 组上限时拒绝多出的组并给出提示', () {
      const max = ToolActivationState.maxGroups;
      final start = ToolActivationState(
        groups: {ToolGroup.map, ToolGroup.file, ToolGroup.phone},
      );
      final outcome = registry.processActivateTools(['trend'], start);

      expect(max, 3);
      expect(outcome.state.activeGroups.length, max);
      expect(outcome.state.activeGroups.contains(ToolGroup.trend), isFalse);
      expect(outcome.overflow, ['trend']);

      final text = outcome.describe();
      expect(text, contains('上限'));
      expect(text, contains('trend'));
    });

    test('未识别的组名进 unknown 并列出可用组', () {
      final outcome = registry.processActivateTools(['browser'], ToolActivationState());
      expect(outcome.state.activeGroups, isEmpty);
      expect(outcome.unknown, ['browser']);
      expect(outcome.describe(), contains('未识别'));
      expect(outcome.describe(), contains('map'));
    });

    test('重复激活同一组不重复计数', () {
      final start = ToolActivationState(groups: {ToolGroup.map});
      final outcome = registry.processActivateTools(['map'], start);
      expect(outcome.state.activeGroups, {ToolGroup.map});
      expect(outcome.added, isEmpty);
    });
  });

  group('tools 数组稳定性', () {
    tearDown(ToolRegistry.reset);

    test('首次激活扩数组，停用与重置都不缩短', () {
      final reg = ToolRegistry.createForTest();
      reg.init();
      ToolRegistry.setTestInstance(reg);

      final basicNames = reg.schemasForState(ToolActivationState()).map((s) => s['name']);

      final activated = reg
          .processActivateTools(['file'], ToolActivationState())
          .state;
      final activatedNames = reg.schemasForState(activated).map((s) => s['name']);
      expect(activatedNames.length, greaterThan(basicNames.length));

      final deactivated = reg.processActivateTools(['-file'], activated).state;
      expect(reg.schemasForState(deactivated).map((s) => s['name']),
          activatedNames);

      final reset = reg.processActivateTools([], deactivated).state;
      expect(reg.schemasForState(reset).map((s) => s['name']), activatedNames);
    });
  });

  group('ToolActivationStore', () {
    test('未载入会话时同步读取为仅 basic', () {
      final store = ToolActivationStore.instance;
      store.clearAll();
      expect(store.stateOf('c1').activeGroups, isEmpty);
      expect(store.groupLabelOf('readFile'), 'file');
      expect(store.groupLabelOf('不存在的工具'), isNull);
    });
  });
}
