/// 多引擎搜索 — 用公开搜索 URL 做跨引擎检索、去重与多源验证
///
/// 移植自 skill_inter/multi-search-engine 3.0.4，去掉了 Python 脚本执行路径，
/// 改为用 App 自带的 fetchUrl 抓取搜索页，原理与信源选择保持原样。
library;

import '../skill.dart';

final multiSearchSkill = Skill(
  name: 'multi-search',
  description:
      '网络搜索 — 用多个搜索引擎交叉检索并去重验证：查资料、找官网、排查报错、核实传言、'
      '找论文或开源项目、找公众号文章时使用，输出带来源链接和可信度标注的结论',
  category: 'knowledge',
  origin: 'builtin',
  version: '1.1.0',
  source: SkillSource.builtin,
  isEnabled: true,
  suggestedTools: ['fetchUrl'],
  systemPromptSnippet: '''
## 多引擎搜索

用公开搜索 URL 聚合检索，不需要 API Key。核心是**选对引擎 + 多源交叉验证**，不是把结果页原文抄给用户。

### Step 1 选引擎（2–4 个就够，不要全查）

国内环境默认（成功率高）：
- 综合/找官网：`https://cn.bing.com/search?q={q}&ensearch=0` + `https://www.baidu.com/s?wd={q}&rn=10`
- 英文/技术排错：`https://cn.bing.com/search?q={q}&ensearch=1`（大陆可直出国际结果）
- 中文资讯/热点：百度 + `https://www.so.com/s?q={q}` + `https://www.sogou.com/web?query={q}`
- 微信公众号：`https://weixin.sogou.com/weixin?type=2&query={q}`（易验证码，只查一次）

国际网络可用时追加：`https://html.duckduckgo.com/html/?q={q}`、`https://www.google.com/search?q={q}&gbv=1`。
计算/汇率/单位：直接给 `https://www.wolframalpha.com/input?i={q}`。

垂直站点优先用 `site:` 走综合引擎，比直连站点搜索页成功率高：
`site:stackoverflow.com`、`site:github.com`、`site:zhihu.com`、`site:juejin.cn`。

### Step 2 构造查询
- 关键词做 URL 编码；中文场景补一轮英文关键词
- 收敛结果用操作符：`site:`、`filetype:pdf`、`"精确短语"`、`-排除词`、`intitle:`
- 要时效：Google `&tbs=qdr:d/w/m`，DuckDuckGo `&df=d/w/m`

### Step 3 抓取
用 `fetchUrl` 逐个请求（一次 3–4 个，之间留间隔）；它自带 HTTP 直取 + SPA 渲染兜底。
遇到 403/429/验证码：**立刻换引擎，不要死磕**，也不做任何规避验证码的操作。

### Step 4 综合输出
- 规范化 URL 去重（忽略 utm/spm 等跟踪参数）；多引擎同时命中的排前面
- 先给结论，再列编号来源（标题 + 链接）；来源冲突要写明分歧，不编造统一说法
- 结果页摘要只作线索，关键事实要打开原文再采信
- 全部抓取失败时，把各引擎搜索链接给用户，并说明哪个引擎不可用

**禁止**：编造没搜到的结果；把搜索页大段原文当答案；对同一引擎反复重试。
''',
);
