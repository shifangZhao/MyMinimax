import 'decision_engine.dart';

/// 智能体引擎的装配壳。
///
/// 这里原本还有一整套 `process / submitToolResult / _executeStream` 流式循环（183 行），
/// 与 `ChatRepository.sendMessageStream` 是两套并行的 agent 循环：没有 hook、没有取消/暂停、
/// 没有上下文压缩、没有工具组激活，而且早已无人调用。唯一活着的入口只要 [decisionEngine]。
/// 两套循环并存的代价是规则永远只在一侧更新，因此删掉旧循环，只保留决策层。
class AgentEngine {
  AgentEngine();

  final DecisionEngine _decisionEngine = DecisionEngine();

  DecisionEngine get decisionEngine => _decisionEngine;
}
