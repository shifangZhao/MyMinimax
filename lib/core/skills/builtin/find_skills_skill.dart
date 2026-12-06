/// 技能发现 — 按场景匹配已装技能，必要时去技能市场搜可安装的技能
///
/// 移植自 skill_inter/find-skills 1.7.0，把桌面端的路径扫描 / curl / git 换成
/// App 的 listFiles/readFile/fetchUrl，安装一步改为"写入 SKILL.md + 提示重扫"。
library;

import '../skill.dart';

final findSkillsSkill = Skill(
  name: 'find-skills',
  description:
      '技能发现 — 用户不知道用什么能力、想找/装某个技能时使用：先在本机已装技能里按场景匹配，'
      '再去 SkillHub / 虾评 / GitHub 搜可安装的技能，给出推荐理由与安装方式',
  category: 'meta',
  origin: 'builtin',
  version: '1.1.0',
  source: SkillSource.builtin,
  isEnabled: true,
  suggestedTools: ['listFiles', 'readFile', 'grep', 'fetchUrl', 'writeFile', 'skill_load'],
  requiredGroups: ['file'],
  systemPromptSnippet: '''
## 技能发现

用户描述一个场景、或直接说"找个技能/装个技能"时，按三层顺序找，别一上来就上网搜。

### 第一层：本机已装（最快，先做）
1. 当前会话的技能目录里已有的技能先过一遍（name + description 语义匹配）
2. 需要看细节时扫工作区：`skills/` 和 `.claude/skills/` 下每个子目录的 `SKILL.md`
   （`listFiles` 列目录 → `readFile` 读 frontmatter，`grep` 按关键词找）
3. 命中就直接推荐，并说清"它解决什么、什么时候触发"，需要时用 `skill_load` 加载

### 第二层：远程技能市场（本机没有才搜）
- SkillHub：`https://lightmake.site/api/v1/search?q={关键词}&limit=10`（中英文各搜一次，score < 0.05 的丢掉）
- 虾评（中文技能更相关）：`https://xiaoping.coze.com/api/skills/search?q={关键词}&limit=10`
- GitHub：`https://api.github.com/search/repositories?q={关键词}+skill+in:name,description&per_page=10`
  （仓库搜索匿名可用；代码搜索 `filename:SKILL.md` 需要 Token，没有就跳过）

用 `fetchUrl` 取 JSON / 页面。搜不到就如实说"市场上没有对口的"。

### 第三层：推荐与安装
- 推荐要给**理由**：命中用户哪个需求点、和现有技能是否重复、装它值不值
- **手机端没有 npx / git**：市场页上抄来的 `npx skills add …`、`git clone …` 不要直接甩给用户，
  要么按下面的方式落地，要么明确写"这条命令只能在电脑上跑"
- 安装落地：用 `fetchUrl` 取到该技能的 `SKILL.md` 原文 → `writeFile` 写到 `skills/{技能名}/SKILL.md`
  （这个工具会弹确认，先把路径和用途讲清楚，让用户点确认）→ 直接 `skill_load("{技能名}")` 试加载，
  找不到会自动重扫一次；仍失败就是 frontmatter 不合格，说清楚并修
- 装完告诉用户：现在就能用，不用重启 App
- 只拿到一个技能包里的单个文件、拿不到其余依赖时，说明"只能装主文件，附属资源缺失"
- 拿不到原文（需要登录、付费、私有仓库）→ 明确说明，给链接让用户自己处理

### 输出顺序
1. 一句话结论（推荐哪个 / 没有合适的）
2. 候选清单：名称 + 一句话能力 + 来源（本机/市场）+ 推荐理由
3. 下一步动作（加载 / 安装 / 需要用户确认）
''',
);
