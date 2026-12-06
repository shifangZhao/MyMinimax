/// Skill 创作指南 — 教模型写出可被本 App 加载、真正省上下文的 SKILL.md
///
/// 移植自 skill_inter/skill-creator 0.1.0，按本 App 的加载规则（工作区 skills/ 与
/// .claude/skills/ 下每个子目录的 SKILL.md）改写，去掉 Python 脚手架脚本部分。
library;

import '../skill.dart';

final skillCreatorSkill = Skill(
  name: 'skill-creator',
  description:
      '技能创作 — 用户要新建或改写一个技能（SKILL.md）时使用：给出 frontmatter 规范、'
      '内容取舍原则、渐进式披露结构和创建后的自检清单',
  category: 'meta',
  origin: 'builtin',
  version: '1.1.0',
  source: SkillSource.builtin,
  isEnabled: true,
  suggestedTools: ['writeFile', 'readFile', 'listFiles', 'mkdir', 'grep', 'skill_load'],
  requiredGroups: ['file'],
  systemPromptSnippet: '''
## Skill 创作

技能是"按需加载的操作手册"，不是文档。目标是让模型在该用的时候知道怎么做，且不白占上下文。

### 一、目录与文件
```
skills/{skill-name}/
├── SKILL.md      ← 必需：YAML frontmatter + Markdown 正文
├── references/   ← 可选：需要时再读的细节（大表、schema、规范全文）
└── assets/       ← 可选：产出要用的模板/图片/字体
```
本 App 扫描工作区的 `skills/` 和 `.claude/skills/`，只认每个子目录下的 `SKILL.md`。
`hooks/`、`scripts/` 这类目录会被直接忽略：不读取、不执行，写了也不会有人跑。
需要"程序化"的步骤，就在正文里写成用现有工具（`python_run`、`readFile` 等）的可执行步骤。

### 二、frontmatter 只写有用的
```markdown
---
name: kebab-case-name
description: 一句话说清"能做什么 + 什么时候用"，这是模型决定要不要加载的唯一依据
---
```
`name` 必须与目录名一致；`description` 要包含用户真实会说的场景词（同义说法一起写）。
不要写 version/license/author 这类模型用不上的字段。

### 三、正文怎么写
1. **先写"什么时候用"，再写"怎么做"**：触发场景放在最前面，一句一条
2. **只写模型不会的东西**：默认模型已经很聪明，别解释常识，别复述工具说明
3. **给流程，不给散文**：编号步骤 + 判断条件 + 输出要求
4. **写清边界**：什么情况不要用这个技能、失败怎么降级、什么绝对不能做
5. **正文控制在 500 行内**：细节拆到 `references/xxx.md`，并在正文里写清"什么时候读哪个文件"

### 四、自由度匹配
- 多种做法都行 → 给原则和判断标准（高自由度）
- 有推荐套路 → 给步骤 + 参数说明（中自由度）
- 一步错就废 → 给固定顺序和精确参数（低自由度）

### 五、创建流程（必须真的落盘）
1. 问清三件事：解决什么场景、用户会怎么说、需要哪些工具（工具名要真实存在）
2. `mkdir` 建 `skills/{skill-name}` → `writeFile` 写 `skills/{skill-name}/SKILL.md`
   - `writeFile` 会弹确认，**先把路径和内容讲清楚再调**，不要跳过
   - 路径基于工作目录根（如 `skills/weekly-report/SKILL.md`），不要用绝对路径
3. `readFile` 回读一次，确认写进去了、frontmatter 没坏
4. 自检：
   - description 能不能让模型在"用户没说技能名"时也命中？
   - 有没有可以删掉却不影响执行的段落？
   - 提到的工具名、路径是否真实存在？
   - 失败/边界情况写了没有？
5. 写完立刻 `skill_load("{skill-name}")` 自测一次：找不到会自动重扫，再找不到就说明 frontmatter 有问题，回去修
6. 告诉用户：已写到 `skills/{name}/SKILL.md`，现在就能用（不需要重启 App）

**当前已内置的 6 个技能**：plan、self-improving、multi-search、find-skills、skill-creator、humanizer。
不要说"加载器只认某几个"——只要写进 `skills/` 就会出现在技能目录里。

**落盘失败怎么办**：用户拒绝确认、路径不可写、目录不存在 → 如实说明卡在哪一步，
可以在对话里给出完整 SKILL.md 内容让用户自己保存，但**不许谎称已经创建成功**。

### 六、不要做
- 不要创建 README.md / CHANGELOG.md / 安装说明等附属文档
- 不要把同一个知识同时写在正文和 reference 里
- 不要为了"显得完整"堆砌示例；一个能跑通的例子胜过五个泛泛而谈的
''',
);
