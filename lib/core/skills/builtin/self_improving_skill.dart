/// Self-Improving 技能 — 自我反思/纠正/学习的文件制记忆体系
///
/// 记忆存储在 App 数据目录 self-improving/（SelfImprovingStore 管理）：
/// memory.md（HOT 层 ≤100 行，每轮注入系统提示）+ corrections.md（纠正日志）
/// + heartbeat-state.md（心跳整理状态）。细则（learning/operations/boundaries）
/// 通过本 skill 的 systemPromptSnippet 提供，AI 用 skill_load 按需查看。
library;

import '../skill.dart';

final selfImprovingSkill = Skill(
  name: 'self-improving',
  description:
      '自我改进记忆体系 — 用户纠正你/指出错误/表达偏好时立即记录，知识长期复利。'
      '记忆以 Markdown 分层文件存储（memory.md 热层 + corrections 日志 + 项目命名空间），'
      '心跳任务定期整理。涉及记忆读写、用户纠正处理、记忆整理时使用。',
  category: 'memory',
  origin: 'builtin',
  version: '1.2.16',
  source: SkillSource.builtin,
  isEnabled: true,
  suggestedTools: ['memory_change', 'memory_list', 'memory_search', 'memory_delete'],
  systemPromptSnippet: '''
## Self-Improving 记忆体系

记忆以 Markdown 分层文件存储（self-improving/ 目录，由 App 管理）：
- **memory.md**：HOT 层，≤100 行，最常用的偏好/事实/模式，每轮自动注入你的系统提示
- **corrections.md**：纠正日志（追加式），心跳任务定期消化进 memory.md
- **heartbeat-state.md**：心跳整理状态

条目格式：`- [类别:键] 内容`，键前加 `!` 表示用户明确要求。
同类别同键只保留一条：再次写入会覆盖旧值，不会堆重复。

### 写入规则

用 memory_change 记录，它会同时写入结构化存储（设置页可见）与 memory.md：
- 用户明确说出的用 `confidence=high`，推断的用 `medium`；高置信条目不会被之后的推断覆盖
- 标准键（answerStyle / namePreference / prohibitedItems 等）会直接生成行为指令，必须使用标准名称
- 非标准信息（宠物、经历、爱好）用自定义键或省略 key

### 学习触发规则（何时写记忆）

| 触发 | 置信度 | 动作 |
|------|--------|------|
| "不，应该做 X" / "你搞错了" | high | 立即用 memory_change 覆盖原键 |
| "我之前说过……" | high | 标记为重复纠正，提升优先级 |
| "以后总是/永远不要 X" | high | 提升为偏好或禁忌 |
| 同类纠正出现 3 次 | high | 主动询问用户是否固化为永久偏好 |

### 不触发学习的情况

沉默不是确认；单次实例不成模式；假设性讨论不记；第三方偏好（"某人喜欢……"）不记；绝不推断偏好。

### 用户记忆命令

- "你知道我哪些事？" → memory_list 查看（带序号）
- "忘掉 X" → memory_delete（id=序号 精确删除，或 keyword 模糊删除）
- "我最近纠正过你什么？" → memory_search 搜索 corrections

### 整理规则（心跳任务执行）

1. corrections.md 中出现 3 次的同类纠正 → 提升为 memory.md 偏好条目
2. memory.md 超 100 行 → 把 30 天未使用的条目降级到 index.md（WARM 层）
3. 每次整理后更新 heartbeat-state.md 的 lastRun/lastAction
''',
);
